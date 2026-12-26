#!/usr/bin/env python3
"""
Pretend to be the robot car, so the phone app can be tried without the hardware.

Terminal 1:  python3 web/mock_car.py
Terminal 2:  ROBOT_CAR_IP=127.0.0.1 python3 web/server.py
Phone/Mac:   http://<mac-ip>:8080/app

Follows the same TCP protocol and timing as src/main.cpp:
  - one client at a time; a connection is only picked up once it has sent
    something (like WiFiServer.available() on the R4), then READY + MODE
  - car state (mode, speed, settings, uptime) survives reconnects, like the board
  - distance readings "angle,cm": every 150 ms when idle, 45 ms while sweeping
    (RADAR, COP), 20 ms in FASTSCAN with SCAN:ALERT under 40 cm
  - P heartbeat: TEL: every 200 ms while it keeps coming; after 1 s of silence
    SAFE:LINK_LOST, self-driving modes drop to STANDBY (MANUAL just stops), and the
    connection stays open; after 4 s of silence an app connection is closed
  - mode chatter: LINE:/LINE_RAW:, OA:..., FOLLOW:..., COP:..., PROX:...
  - sounds block for about as long as the real ones, then SOUND:<NAME>
"""

import argparse
import math
import random
import select
import socket
import threading
import time

PORT = 3000
MODES = ["STANDBY", "MANUAL", "OBSTACLE", "LINE", "RADAR", "FOLLOW", "FASTSCAN", "COP"]
STANDBY, MANUAL, OBSTACLE, LINE, RADAR, FOLLOW, FASTSCAN, COP = range(8)

# Timings from main.cpp (seconds)
HB_TIMEOUT    = 1.0
HB_DROP       = 4.0
TEL_EVERY     = 0.2
RSSI_EVERY    = 2.0
SWEEP_DEG     = 4
SWEEP_EVERY   = 0.045
FASTSCAN_EVERY = 0.020
IDLE_DIST     = 0.150
STAT_EVERY    = 0.150
GUARD_EVERY   = 0.180
GUARD_WARN, GUARD_BLOCK = 30, 10
COP_STAT_EVERY = 0.2
SCAN_DIST     = 40
LINK_CHECK    = 0.25

# M<nnn> sounds: name and roughly how long the real one blocks the board
SOUNDS = {
    1: ("HORN", 0.53), 2: ("TUNE", 0.74), 3: ("BEEP", 0.17), 4: ("DOUBLE", 0.33),
    5: ("SIREN", 1.65), 6: ("POLICE", 2.1), 7: ("ALARM", 1.2), 8: ("ROBOT", 1.1),
    9: ("LASER", 0.8), 10: ("POWERUP", 0.66), 11: ("POWERDOWN", 0.6), 12: ("SUCCESS", 0.55),
    13: ("ERROR", 0.7), 14: ("WHISTLE", 0.9), 15: ("CRICKET", 1.0), 16: ("FANFARE", 1.2),
    17: ("BIRTHDAY", 3.4), 18: ("TWINKLE", 3.0), 19: ("JINGLE", 3.0), 20: ("ODE", 3.4),
}


def to_int(s):
    """Arduino String.toInt(): leading digits, 0 if none."""
    n = ""
    for ch in s:
        if not ch.isdigit():
            break
        n += ch
    return int(n) if n else 0


class Car:
    def __init__(self):
        self.boot = time.time()
        self.mode, self.spd, self.man_cmd = MANUAL, 180, "S"
        self.line_thresh, self.obstacle = 350, 25
        self.motor_l = self.motor_r = 0
        self.guard_on = self.guard_warn = self.guard_blocked = False
        self.guard_dist, self.guard_t = 200, 0.0
        self.cop_locked, self.cop_angle, self.cop_t = False, 90, 0.0
        self.s_angle, self.s_dir, self.s_t = 90, 1, 0.0
        self.s_hold, self.s_hold_end = False, 0.0
        self.stat_t = 0.0
        self.hb_active = self.app_client = False
        self.hb_last = self.tel_t = self.rssi_t = 0.0
        self.rssi = -55
        self.sbuf = ""
        # link: the one adopted client; pending: connected but not handed over yet
        self.link = None
        self.link_check_t = 0.0
        self.pending = []
        self.pending_lock = threading.Lock()

    # ── output (USB echo is skipped; only the TCP client gets lines) ──
    def outln(self, text):
        if self.link is None:
            return
        try:
            self.link.sendall((text + "\r\n").encode())
        except OSError:
            pass   # the board notices on its next connected() check, so do we

    # ── simulated world ──
    def now(self):
        return time.time()

    def get_dist(self):
        t = self.now()
        d = 70 + 55 * math.sin(t * 0.8) + 12 * math.sin(math.radians(self.s_angle) * 5)
        d += random.uniform(-2, 2)
        return int(max(0, min(200, d)))

    def line_raw(self):
        w = int(120 * math.sin(self.now() * 1.4))
        return 330 + w, 300 - w, 520 + w

    # ── motors ──
    def go(self, l, r):
        self.motor_l, self.motor_r = max(-255, min(255, l)), max(-255, min(255, r))

    def fwd(self): self.go(self.spd, self.spd)
    def bwd(self): self.go(-self.spd, -self.spd)
    def lft(self): self.go(-self.spd, self.spd)
    def rgt(self): self.go(self.spd, -self.spd)

    def stp(self):
        self.man_cmd = "S"
        self.motor_l = self.motor_r = 0

    def stop_motors(self):
        self.motor_l = self.motor_r = 0

    def block(self, seconds):
        """The board is busy (delay(), a sound): nothing is read or sent meanwhile."""
        time.sleep(seconds)

    # ── commands (processChar in main.cpp) ──
    def process_char(self, c):
        if c == "\r":
            return
        if c == "\n":
            self.sbuf = ""
            return
        self.sbuf += c
        head = self.sbuf[0]
        is_param = head in "WVOTM"
        if is_param and len(self.sbuf) == 4:
            print(f"[mock car] command {self.sbuf}", flush=True)
            v = to_int(self.sbuf[1:])
            self.sbuf = ""
            if head == "W":
                self.s_angle = max(0, min(180, v))
                self.s_hold, self.s_hold_end = True, self.now() + 0.8
            elif head == "V":
                self.spd = max(80, min(255, v))
                self.outln(f"SPD:{self.spd}")
            elif head == "O":
                self.obstacle = max(10, min(100, v))
            elif head == "T":
                self.line_thresh = max(0, min(999, v))
            elif head == "M":
                name, secs = SOUNDS.get(v, (None, 0))
                self.block(secs)
                self.outln(f"SOUND:{name}" if name else "SOUND:UNKNOWN")
            return
        if len(self.sbuf) != 1 or is_param:
            return

        if c != "P":
            print(f"[mock car] command {c}", flush=True)
        if c == "P":
            self.hb_active, self.hb_last, self.app_client = True, self.now(), True
        elif c == "H":
            self.block(SOUNDS[1][1]); self.outln("SOUND:HORN")
        elif c == "J":
            self.block(SOUNDS[2][1]); self.outln("SOUND:TUNE")
        elif c in "01234567":
            self.mode, self.cop_locked = int(c), False
            self.stp()
            self.outln(f"MODE:{MODES[self.mode]}")
        elif c in "FBLRS":
            self.man_cmd = c
        elif c == "+":
            self.spd = min(255, self.spd + 20); self.outln(f"SPD:{self.spd}")
        elif c == "-":
            self.spd = max(80, self.spd - 20); self.outln(f"SPD:{self.spd}")
        elif c == "G":
            self.guard_on, self.guard_warn = not self.guard_on, False
            self.outln("PROX:ON" if self.guard_on else "PROX:OFF")
        elif c == "K":
            self.cop_locked = not self.cop_locked
            if self.cop_locked:
                self.cop_angle = self.s_angle
                self.outln(f"COP:LOCKED,{self.cop_angle}")
            else:
                self.outln("COP:SCANNING")
        self.sbuf = ""

    # ── link (handleCommands in main.cpp) ──
    def drop_link(self, why):
        print(f"[mock car] client gone ({why})", flush=True)
        try:
            self.link.close()
        except OSError:
            pass
        self.link = None

    def handle_commands(self):
        now = self.now()
        if self.link is None:
            self.adopt_pending()
        elif now - self.link_check_t >= LINK_CHECK:
            self.link_check_t = now
            try:
                if select.select([self.link], [], [], 0)[0] and not self.link.recv(1, socket.MSG_PEEK):
                    self.drop_link("closed")
            except OSError:
                self.drop_link("error")

        if self.link is None:
            return
        try:
            while select.select([self.link], [], [], 0)[0]:
                data = self.link.recv(256)
                if not data:
                    self.drop_link("closed")
                    return
                for ch in data.decode(errors="ignore"):
                    self.process_char(ch)
                    if self.link is None:
                        return
        except OSError:
            self.drop_link("error")

    def adopt_pending(self):
        """Hand over the first waiting connection that has data, like tcpServer.available()."""
        with self.pending_lock:
            for conn in list(self.pending):
                try:
                    if not select.select([conn], [], [], 0)[0]:
                        continue
                    if not conn.recv(1, socket.MSG_PEEK):
                        raise OSError("closed before sending anything")
                except OSError:
                    self.pending.remove(conn)
                    conn.close()
                    continue
                self.pending.remove(conn)
                self.link, self.link_check_t = conn, self.now()
                self.hb_active = self.app_client = False
                self.sbuf = ""
                print("[mock car] client connected", flush=True)
                self.outln("READY:EraX Robot")
                self.outln(f"MODE:{MODES[self.mode]}")
                return

    # ── heartbeat + telemetry (handleAppLink) ──
    def handle_app_link(self):
        now = self.now()
        if self.app_client and self.link is not None and now - self.hb_last > HB_DROP:
            print("[mock car] app silent, closing its connection", flush=True)
            self.drop_link("heartbeat")
            self.app_client = self.hb_active = False
            return
        if not self.hb_active:
            return
        if now - self.hb_last > HB_TIMEOUT:
            self.hb_active = False
            self.stp()
            self.outln("SAFE:LINK_LOST")
            print("[mock car] heartbeat lost: stopped", flush=True)
            if self.mode != MANUAL:
                self.mode, self.cop_locked = STANDBY, False
                self.outln("MODE:STANDBY")
            return
        if now - self.rssi_t >= RSSI_EVERY:
            self.rssi_t = now
            self.rssi = -52 - random.randint(0, 6)
        if now - self.tel_t < TEL_EVERY:
            return
        self.tel_t = now
        ll, lm, lr = self.line_raw()
        # TEL:mode,speed,motorL,motorR,lineL,lineM,lineR,lineThresh,obstacleDist,rssi,uptimeSec,guard
        self.outln(
            f"TEL:{self.mode},{self.spd},{self.motor_l},{self.motor_r},{ll},{lm},{lr},"
            f"{self.line_thresh},{self.obstacle},{self.rssi},{int(now - self.boot)},{int(self.guard_on)}"
        )

    # ── proximity guard (handleGuard) ──
    def handle_guard(self):
        if not self.guard_on:
            self.guard_blocked = False
            return
        now = self.now()
        if now - self.guard_t < GUARD_EVERY:
            return
        self.guard_t = now
        forward = self.motor_l > 0 and self.motor_r > 0
        self.guard_dist = self.get_dist()
        if self.guard_dist < GUARD_BLOCK:
            if forward:
                self.stop_motors()
            if not self.guard_blocked:
                self.guard_blocked = True
                self.outln(f"PROX:BLOCKED,{self.guard_dist}")
            self.guard_warn = True
        else:
            self.guard_blocked = False
            if self.guard_dist < GUARD_WARN:
                self.outln(f"PROX:ALERT,{self.guard_dist}")
                self.guard_warn = True
            elif self.guard_warn:
                self.outln("PROX:CLEAR")
                self.guard_warn = False

    # ── sweeps ──
    def radar_step(self):
        now = self.now()
        if now - self.s_t < SWEEP_EVERY:
            return
        self.s_t = now
        if self.s_hold:
            if now < self.s_hold_end:
                self.outln(f"{self.s_angle},{self.get_dist()}")
                return
            self.s_hold = False
        self.sweep_angle()
        self.outln(f"{self.s_angle},{self.get_dist()}")

    def sweep_angle(self):
        self.s_angle += self.s_dir * SWEEP_DEG
        if self.s_angle >= 180:
            self.s_angle, self.s_dir = 180, -1
        if self.s_angle <= 0:
            self.s_angle, self.s_dir = 0, 1

    def fast_scan_step(self):
        now = self.now()
        if now - self.s_t < FASTSCAN_EVERY:
            return
        self.s_t = now
        self.sweep_angle()
        d = self.get_dist()
        self.outln(f"{self.s_angle},{d}")
        if d < SCAN_DIST:
            self.outln(f"SCAN:ALERT,{self.s_angle},{d}")

    def idle_dist(self, angle_text):
        now = self.now()
        if now - self.s_t >= IDLE_DIST:
            self.s_t = now
            self.outln(f"{angle_text},{self.get_dist()}")

    # ── self-driving modes ──
    def do_line(self):
        ll, lm, lr = self.line_raw()
        L, M, R = ll < self.line_thresh, lm < self.line_thresh, lr < self.line_thresh
        s = self.spd
        if not L and M and not R: self.fwd()
        elif L and M and not R:   self.go(s * 3 // 4, s)
        elif not L and M and R:   self.go(s, s * 3 // 4)
        elif L and not M and not R: self.lft()
        elif not L and not M and R: self.rgt()
        elif L and M and R:       self.fwd()
        else:                     self.stp()
        now = self.now()
        if now - self.stat_t >= STAT_EVERY:
            self.stat_t = now
            self.outln(f"LINE:{int(L)}{int(M)}{int(R)}")
            self.outln(f"LINE_RAW:{ll},{lm},{lr}")

    def do_obstacle(self):
        d = self.get_dist()
        if d > self.obstacle:
            self.fwd()
            now = self.now()
            if now - self.stat_t >= STAT_EVERY:
                self.stat_t = now
                self.outln(f"OA:FWD,{d}")
            return
        # The real car blocks for ~3 s here: stop, look left and right, back off, turn.
        self.stp(); self.block(0.15)
        self.outln(f"OA:OBSTACLE,{d}")
        d_left = d_right = 0
        for a in range(90, 161, 10):
            self.s_angle = a; self.block(0.07)
            rd = self.get_dist(); self.outln(f"{a},{rd}")
            if a == 160: d_left = rd
        for a in range(160, 19, -10):
            self.s_angle = a; self.block(0.07)
            rd = self.get_dist(); self.outln(f"{a},{rd}")
            if a == 20: d_right = rd
        for a in range(20, 91, 10):
            self.s_angle = a; self.block(0.05)
            self.outln(f"{a},{self.get_dist()}")
        self.outln(f"OA:LEFT={d_left},RIGHT={d_right}")
        self.bwd(); self.block(0.35); self.stp(); self.block(0.1)
        if d_left >= d_right and d_left > 15:
            self.outln("OA:TURN_LEFT"); self.lft(); self.block(0.5); self.stp()
        elif d_right > 15:
            self.outln("OA:TURN_RIGHT"); self.rgt(); self.block(0.5); self.stp()
        else:
            self.outln("OA:BLOCKED")
            self.bwd(); self.block(0.6); self.stp()
            self.rgt(); self.block(0.7); self.stp()

    def do_follow(self):
        d = self.get_dist()
        if d < 15:   self.bwd(); st = "CLOSE"
        elif d < 25: self.stp(); st = "OK"
        elif d < 55: self.fwd(); st = "NEAR"
        else:        self.stp(); st = "LOST"
        now = self.now()
        if now - self.stat_t >= STAT_EVERY:
            self.stat_t = now
            self.outln(f"FOLLOW:{st},{d}")

    # ── loop() ──
    def loop_once(self):
        self.handle_commands()
        self.handle_app_link()
        self.handle_guard()

        m = self.mode
        if m == RADAR:
            self.radar_step()
        elif m == COP:
            if not self.cop_locked:
                self.radar_step()
            elif self.now() - self.cop_t >= COP_STAT_EVERY:
                self.cop_t = self.now()
                d = self.get_dist()
                self.outln(f"{self.cop_angle},{d}")
                if d > 150:
                    self.cop_locked = False
                    self.outln("COP:LOST")
                elif d < 15:
                    self.outln(f"COP:CLOSE,{d}")
                elif d < 40:
                    self.outln(f"COP:OK,{d}")
                else:
                    self.outln(f"COP:NEAR,{d}")
        elif m == FASTSCAN:
            self.fast_scan_step()
        elif m in (MANUAL, OBSTACLE):
            self.idle_dist(self.s_angle)
        else:   # LINE, FOLLOW, STANDBY: head centred
            if self.s_angle != 90:
                self.s_angle = 90
                self.block(0.3)
            self.idle_dist("90")

        if m in (STANDBY, RADAR, FASTSCAN):
            self.stp()
        elif m in (MANUAL, COP):
            c = self.man_cmd
            if c == "F":
                self.stop_motors() if self.guard_blocked else self.fwd()
            elif c == "B": self.bwd()
            elif c == "L": self.lft()
            elif c == "R": self.rgt()
            else:          self.stp()
        elif m == OBSTACLE:
            self.do_obstacle()
        elif m == LINE:
            self.do_line()
        elif m == FOLLOW:
            self.do_follow()

    def run(self):
        while True:
            self.loop_once()
            time.sleep(0.005)


def main():
    ap = argparse.ArgumentParser(description="Mock EraX robot car (TCP protocol of src/main.cpp)")
    ap.add_argument("--host", default="127.0.0.1", help="address to listen on (default 127.0.0.1)")
    ap.add_argument("--port", type=int, default=PORT, help=f"TCP port (default {PORT})")
    args = ap.parse_args()

    car = Car()
    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((args.host, args.port))
    server.listen(4)
    print(f"[mock car] listening on {args.host}:{args.port}", flush=True)
    threading.Thread(target=car.run, daemon=True).start()
    try:
        while True:
            conn, addr = server.accept()
            conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            conn.settimeout(1.0)   # a client that stops reading can't freeze the car loop
            with car.pending_lock:
                while len(car.pending) >= 8:   # the R4's socket table is tiny too
                    car.pending.pop(0).close()
                car.pending.append(conn)
            print(f"[mock car] connection from {addr[0]} (waiting for it to send something)", flush=True)
    except KeyboardInterrupt:
        print("\n[mock car] bye")


if __name__ == "__main__":
    main()
