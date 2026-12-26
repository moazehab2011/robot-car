#!/usr/bin/env python3
"""
EraX / ELEGOO Smart Robot Car — Keyboard Control over USB
=========================================================
Connect the car's Arduino UNO R4 to this computer with a USB cable, then:

  1. Upload the firmware (src/main.cpp) to the car
  2. Make sure server.py is NOT connected to the car over Wi-Fi — while a
     Wi-Fi client is connected the firmware ignores USB commands
  3. Run this script on your computer:

     pip install pyserial pynput
     python keyboard_control.py

     # Or specify port manually:
     python keyboard_control.py --port /dev/tty.usbmodem-XXXX
     python keyboard_control.py --port COM3

The script puts the car in MANUAL mode and sends the firmware's heartbeat
('P', every 300 ms). If this script crashes, the cable is pulled or the
computer sleeps, the car stops by itself within a second.

Controls:
  W / ↑       Forward
  S / ↓       Backward
  A / ←       Turn Left
  D / →       Turn Right
  Space       Stop
  + / =       Speed Up
  - / _       Speed Down
  Q / Esc     Quit
"""

import sys
import time
import argparse
import threading
import serial
import serial.tools.list_ports
from pynput import keyboard

HEARTBEAT_S = 0.3   # firmware stops the motors after 1 s without a 'P'

# ── Argument parsing ──────────────────────────────────────────────────────────
parser = argparse.ArgumentParser(description="Keyboard control for the robot car (USB)")
parser.add_argument("--port", default=None, help="Serial port (auto-detected if omitted)")
parser.add_argument("--baud", default=115200, type=int,
                    help="Baud rate (default: 115200, matches Serial.begin in main.cpp)")
parser.add_argument("--no-heartbeat", action="store_true",
                    help="Don't send the 'P' heartbeat (car will NOT auto-stop if this script dies)")
args = parser.parse_args()

# ── Auto-detect Arduino serial port ──────────────────────────────────────────
def find_arduino_port():
    keywords = ["arduino", "ch340", "ch341", "cp210", "ftdi", "usbserial", "usb serial", "usbmodem", "1a86", "2341"]
    for port in serial.tools.list_ports.comports():
        info = ((port.description or "") + (port.hwid or "")).lower()
        if any(k in info for k in keywords):
            return port.device
    return None

port = args.port or find_arduino_port()

if not port:
    print("ERROR: Could not auto-detect Arduino.")
    print("  Available ports:")
    for p in serial.tools.list_ports.comports():
        print(f"    {p.device}  —  {p.description}")
    print("\nSpecify manually: python keyboard_control.py --port /dev/tty.XXX")
    sys.exit(1)

try:
    # write_timeout: a wedged port raises instead of freezing the key handler
    ser = serial.Serial(port, args.baud, timeout=0.1, write_timeout=1)
    time.sleep(2)  # wait for Arduino to reset after USB connect
except serial.SerialException as e:
    print(f"ERROR: Could not open {port}: {e}")
    sys.exit(1)

# ── State ─────────────────────────────────────────────────────────────────────
pressed  = set()   # currently held keys
last_cmd = None    # last sent command (avoid sending duplicates)
running  = threading.Event(); running.set()
io_lock  = threading.RLock()  # guards writes AND last_cmd: heartbeat must never resend a stale key

def write(data: bytes) -> bool:
    """Write to the car; on failure stop everything instead of crashing a thread."""
    with io_lock:
        try:
            ser.write(data)
            return True
        except (serial.SerialException, OSError) as e:
            if running.is_set():
                print(f"\n  ERROR: lost the serial port ({e}). Quitting.")
            running.clear()
            return False

# ── Command logic ─────────────────────────────────────────────────────────────
def resolve_command():
    """Map the set of currently pressed keys to a single drive command."""
    up    = keyboard.Key.up    in pressed or 'w' in pressed
    down  = keyboard.Key.down  in pressed or 's' in pressed
    left  = keyboard.Key.left  in pressed or 'a' in pressed
    right = keyboard.Key.right in pressed or 'd' in pressed

    if up    and not down:  return 'F'
    if down  and not up:    return 'B'
    if left  and not right: return 'L'
    if right and not left:  return 'R'
    return 'S'

def send(cmd):
    """Send a command byte only if it differs from the last one sent."""
    global last_cmd
    with io_lock:   # write + update together, so heartbeat() can't send "PF" after this "S"
        if cmd == last_cmd:
            return
        if not write(cmd.encode()):
            return
        last_cmd = cmd
    labels = {'F': 'FORWARD', 'B': 'BACKWARD', 'L': 'LEFT',
              'R': 'RIGHT',   'S': 'STOP'}
    print(f"\r  Command: {labels.get(cmd, cmd):10}", end='', flush=True)

# ── Background threads ────────────────────────────────────────────────────────
def heartbeat():
    """'P' keeps the car's safety timer happy. A held drive key is repeated with it
    ("PF"), like the phone app, so the car carries on after a brief stall stops it."""
    while running.is_set():
        with io_lock:   # read last_cmd and write in one step (see send())
            cmd = last_cmd if last_cmd in ('F', 'B', 'L', 'R') else ''
            ok = write(('P' + cmd).encode())
        if not ok:
            break
        time.sleep(HEARTBEAT_S)

def drain():
    """The firmware prints distance readings constantly; read and discard them so the
    USB buffer never fills up. Safety messages are shown."""
    buf = b""
    while running.is_set():
        try:
            chunk = ser.read(256)
        except (serial.SerialException, OSError):
            running.clear()
            break
        if not chunk:
            continue
        buf += chunk
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            text = line.decode("utf-8", errors="ignore").strip()
            if text.startswith(("SAFE:", "PROX:BLOCKED", "MODE:")):
                print(f"\r  Car: {text:30}", end='', flush=True)
        if len(buf) > 4096:
            buf = b""

# ── Key event handlers ────────────────────────────────────────────────────────
def on_press(key):
    if not running.is_set():
        return False
    try:
        ch = key.char
        if ch is None:
            pass
        elif ch.lower() == 'q':
            return False                            # quit
        elif ch in ('+', '='):
            write(b'+')
            print("\r  Speed: UP          ", end='', flush=True)
            return
        elif ch in ('-', '_'):
            write(b'-')
            print("\r  Speed: DOWN        ", end='', flush=True)
            return
        else:
            pressed.add(ch.lower())
    except AttributeError:
        if key == keyboard.Key.esc:
            return False                            # quit
        elif key == keyboard.Key.space:
            # Space overrides all — hard stop
            pressed.clear()
            send('S')
            return
        else:
            pressed.add(key)

    send(resolve_command())

def on_release(key):
    if not running.is_set():
        return False
    # Remove the key from pressed set
    try:
        pressed.discard(key.char.lower() if hasattr(key, 'char') and key.char else key)
    except Exception:
        pressed.discard(key)
    send(resolve_command())

# ── UI ────────────────────────────────────────────────────────────────────────
print()
print("╔══════════════════════════════════════════╗")
print("║   Robot Car — Keyboard Control (USB)     ║")
print("╠══════════════════════════════════════════╣")
print("║   W / ↑      Forward                    ║")
print("║   S / ↓      Backward                   ║")
print("║   A / ←      Turn Left                  ║")
print("║   D / →      Turn Right                 ║")
print("║   Space      Stop                       ║")
print("║   + / =      Speed Up                   ║")
print("║   - / _      Speed Down                 ║")
print("║   Q / Esc    Quit                       ║")
print("╚══════════════════════════════════════════╝")
print()
print(f"  Connected to: {port} @ {args.baud} baud")
print("  Car set to MANUAL mode" + ("" if args.no_heartbeat else ", heartbeat on (auto-stop if this script dies)"))
print()

write(b'1')   # MANUAL — drive keys are ignored in Standby and the self-driving modes
threading.Thread(target=drain, daemon=True).start()
if not args.no_heartbeat:
    threading.Thread(target=heartbeat, daemon=True).start()

# ── Main ─────────────────────────────────────────────────────────────────────
try:
    with keyboard.Listener(on_press=on_press, on_release=on_release) as listener:
        while listener.is_alive() and running.is_set():
            listener.join(0.2)
        listener.stop()
finally:
    write(b'S')       # stop the car before exiting
    running.clear()
    try:
        ser.close()
    except Exception:
        pass
    print("\n\n  Stopped car and disconnected.")
