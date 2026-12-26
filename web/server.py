"""
Robot Car — Web Control Server
Run:  python3 server.py
Open: http://localhost:8080

Motor commands → Arduino UNO R4 WiFi via TCP (WiFi, port 3000) — no USB cable needed!
                 Falls back to USB serial if WiFi not reachable.
Camera stream  → ESP32-S3 via WiFi (http://172.20.10.x/stream)

Fan-out architecture: one background thread holds the single ESP32 HTTP
connection; all browser clients subscribe to the shared frame queue so
the ESP32 never gets hammered with multiple simultaneous connections.

Environment overrides (nothing here needs editing for a one-off run):
  ROBOT_CAR_IP=127.0.0.1    talk to mock_car.py (an explicit IP also disables the LAN scan)
  ROBOT_CAR_PORT=3091       car TCP port, for a mock started with --port 3091
  ROBOT_CAR_USB=0           skip the USB fallback (so a mock session never grabs a plugged-in car)
  ROBOT_CAR_WEB_PORT=8092   serve the panel on another port (see config.py)
  ROBOT_CAR_HOST=127.0.0.1  only listen on this machine (default 0.0.0.0 so phones can connect)
  ANTHROPIC_API_KEY=...     key for the AI vision endpoint
"""

import sys, threading, time, glob, socket, queue, base64, os, re, ipaddress
import serial, urllib.request
try:
    import anthropic
except ImportError:          # vision is optional — everything else still works
    anthropic = None
sys.stdout.reconfigure(line_buffering=True)
from flask import Flask, render_template, jsonify, send_from_directory, Response, stream_with_context, request, abort
from flask_socketio import SocketIO, emit
from jinja2 import TemplateNotFound
from werkzeug.exceptions import HTTPException
from config import ESP32_IP, WEB_PORT

# ── Arduino R4 WiFi connection settings ──────────────────────────────
R4_TCP_PORT  = int(os.environ.get("ROBOT_CAR_PORT", "3000"))   # must match TCP_PORT in main.cpp
# home WiFi — auto-detected fallback still works. ROBOT_CAR_IP=127.0.0.1 uses mock_car.py
R4_IP        = os.environ.get("ROBOT_CAR_IP", "192.168.8.52")
R4_SCAN      = "ROBOT_CAR_IP" not in os.environ   # explicit IP → don't sweep the LAN
SERIAL_PORT  = os.environ.get("ROBOT_CAR_SERIAL", "/dev/cu.usbmodem-robot-car")   # USB fallback
USB_FALLBACK = os.environ.get("ROBOT_CAR_USB", "1") != "0"   # ROBOT_CAR_USB=0: never open serial ports
BAUD_RATE    = 115200

SOCK_TIMEOUT    = 2.0    # every blocking socket call on the car link gives up after this
HANDSHAKE_S     = 4.0    # wait this long for the car to say READY / send a reading
LINK_SILENCE_S  = 10.0   # the firmware talks every ≤150 ms; this much silence = dead link
R4_SCAN_EVERY   = 20.0   # full subnet sweep at most this often while the car is missing
RX_LINE_MAX     = 4096   # drop a "line" that never ends (noise on the port)

MAX_CMD_LEN     = 16     # longest command the UI sends is 4-5 chars ("W090", "PF")
_CMD_RE         = re.compile(r"[\x21-\x7e]{1,%d}" % MAX_CMD_LEN)   # printable ASCII, no CR/LF (use fullmatch)

# ── Camera globals ────────────────────────────────────────────────────
CAM_READ_TIMEOUT = 10    # seconds without a byte from the ESP32 before the stream is dropped
MAX_STREAM_SUBS  = 8     # concurrent /camera/stream viewers (each holds a thread)
SUB_QUEUE_LEN    = 5     # frames buffered per viewer; oldest is dropped when a viewer lags
SNAPSHOT_MAX_AGE = 1.5   # /camera/snapshot refuses older frames (AI Follow drives from it)

_cam_ip   = ESP32_IP
_cam_ok   = False
_cam_lock = threading.Lock()

_last_frame    = None        # most recent JPEG cached from the live stream
_last_frame_ts = 0.0         # time.time() when _last_frame arrived
_frame_lock    = threading.Lock()

# Fan-out: subscriber queues (id → queue.Queue)
_subs      = {}
_subs_lock = threading.Lock()

# True while esp32_reader() has an active HTTP connection to the ESP32
_esp32_reading = False

# Only one camera LAN scan at a time (each one opens ~254 sockets)
_scan_lock = threading.Lock()

app = Flask(__name__)
app.config["SECRET_KEY"] = os.urandom(24).hex()   # sessions aren't used; never ship a fixed key
app.config["TEMPLATES_AUTO_RELOAD"] = True
app.config["MAX_CONTENT_LENGTH"] = 16 * 1024      # every POST body here is a few bytes of JSON
# cors_allowed_origins left at its default (same origin only): with "*" any web page the
# user happens to open could connect to this server in the background and drive the car.
sio = SocketIO(app, async_mode="threading", max_http_buffer_size=64 * 1024)

# ── Shared Arduino connection (WiFi TCP or USB serial) ───────────────
# _lock guards every field below. Writes to the link happen under it too, so commands from
# different browser threads never interleave on the wire.
_lock    = threading.Lock()
_ser     = None   # active connection object (socket.socket OR serial.Serial)
_ready   = False
_mode    = "none" # "wifi" | "usb" | "none"
_info    = ""     # human-readable link description for server_status
_conn_id = 0      # bumps on every new connection so the reader resets its line buffer
_rx_seed = b""    # bytes read during the handshake, handed to the reader
_last_rx = 0.0    # time.time() of the last byte received from the car

def serial_write(data: bytes) -> bool:
    """Send bytes to R4 — works for both WiFi TCP and USB serial. Returns False if not sent."""
    global _ready
    with _lock:
        if not _ready or not _ser:
            return False
        try:
            _ser.write(data) if _mode == "usb" else _ser.sendall(data)
            return True
        except Exception as e:
            # Socket timeout / reset / unplugged cable: let connection_manager reconnect.
            print(f"[{_mode}] write failed ({type(e).__name__}) — dropping link")
            _ready = False
            return False

def _mark_dead(conn):
    """Flag the link as dead, but only if conn is still the active connection."""
    global _ready
    with _lock:
        if _ser is conn:
            _ready = False

def _close_ser():
    global _ser, _ready, _mode, _info
    with _lock:
        _ready = False
        _mode  = "none"
        _info  = ""
        s = _ser
        _ser = None
    try:
        if s: s.close()
    except Exception:
        pass

def _status_info():
    with _lock:
        return _ready, _info

# ═══════════════════════════════════════════════════════════════════════
#  R4 DISCOVERY — scan hotspot subnet for the R4's TCP server
# ═══════════════════════════════════════════════════════════════════════
_last_r4_scan = 0.0

def _probe_r4_tcp(ip: str, timeout=0.5) -> bool:
    """Return True if something accepts TCP connections at ip:R4_TCP_PORT."""
    try:
        s = socket.create_connection((ip, R4_TCP_PORT), timeout=timeout)
        s.close()
        return True
    except Exception:
        return False

def find_r4_wifi() -> list:
    """Return candidate IPs for the R4: the known IP if it answers, otherwise the
    hits of a subnet sweep (home WiFi 192.168.8.x, then hotspot 172.20.10.x).
    The sweep runs at most every R4_SCAN_EVERY seconds, and never when
    ROBOT_CAR_IP was set explicitly."""
    global _last_r4_scan
    if R4_IP and _probe_r4_tcp(R4_IP):
        return [R4_IP]
    if not R4_SCAN or time.time() - _last_r4_scan < R4_SCAN_EVERY:
        return []
    _last_r4_scan = time.time()
    print("[wifi] Scanning subnets for R4 TCP server...")
    hits = []
    hits_lock = threading.Lock()
    threads = []
    def probe(ip):
        if _probe_r4_tcp(ip, timeout=0.4):
            with hits_lock:
                hits.append(ip)
    # home WiFi subnet first, then iPhone hotspot fallback
    candidates = [f"192.168.8.{i}" for i in range(2, 255)] + \
                 [f"172.20.10.{i}" for i in range(2, 15)]
    for ip in candidates:
        t = threading.Thread(target=probe, args=(ip,), daemon=True)
        t.start(); threads.append(t)
    for t in threads: t.join(timeout=2)
    order = {ip: i for i, ip in enumerate(candidates)}
    return sorted(hits, key=lambda ip: order.get(ip, 1 << 30))

def _open_r4(ip: str):
    """Connect to ip and confirm it is the car. Returns (sock, leftover_bytes, lines) or None.

    The R4's WiFiServer only hands a connection to the sketch once data is waiting,
    so a newline is sent first (the firmware ignores blank lines). Port 3000 may be some
    other service on the LAN, so motor commands are only sent once it talks like the car:
    a READY: banner or an "angle,distance" reading."""
    try:
        sock = socket.create_connection((ip, R4_TCP_PORT), timeout=SOCK_TIMEOUT)
    except Exception as e:
        print(f"[wifi] Cannot connect to {ip}: {e}")
        return None
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)   # 1-byte commands go out now
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        sock.settimeout(SOCK_TIMEOUT)
        sock.sendall(b"\n")
        buf, lines = b"", []
        deadline = time.time() + HANDSHAKE_S
        while time.time() < deadline:
            try:
                raw = sock.recv(1024)
            except socket.timeout:
                continue
            if not raw:
                break
            buf += raw
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                text = line.decode("utf-8", errors="ignore").strip()
                if text:
                    lines.append(text)
                if text.startswith("READY:") or re.fullmatch(r"\d+,\d+", text):
                    return sock, buf, lines
            if len(buf) > RX_LINE_MAX:
                break
        print(f"[wifi] {ip}:{R4_TCP_PORT} answered but doesn't look like the car (or it is busy with another client)")
    except Exception as e:
        print(f"[wifi] Handshake with {ip} failed: {e}")
    try: sock.close()
    except Exception: pass
    return None

def find_arduino_port():
    """USB fallback — scan for any connected Arduino."""
    if glob.glob(SERIAL_PORT):
        return SERIAL_PORT
    candidates = glob.glob("/dev/cu.usbserial-*") + glob.glob("/dev/cu.usbmodem*")
    return candidates[0] if candidates else None

# ═══════════════════════════════════════════════════════════════════════
#  CONNECTION MANAGER — WiFi TCP first, USB serial fallback
# ═══════════════════════════════════════════════════════════════════════
def _adopt(conn, mode, info, seed=b""):
    global _ser, _ready, _mode, _info, _conn_id, _rx_seed, _last_rx
    with _lock:
        _ser     = conn
        _ready   = True
        _mode    = mode
        _info    = info
        _conn_id += 1
        _rx_seed = seed
        _last_rx = time.time()

def _run_wifi(ip):
    """Try ip; if it's the car, hold the link until it dies. Returns True if it connected."""
    global R4_IP
    opened = _open_r4(ip)
    if not opened:
        return False
    sock, leftover, lines = opened
    R4_IP = ip
    info = f"WiFi — {ip}:{R4_TCP_PORT}"
    _adopt(sock, "wifi", info, leftover)
    serial_write(b"S\n")   # fresh link: start stopped, whatever the car was last told
    print(f"[wifi] Connected to R4 at {ip}:{R4_TCP_PORT}")
    sio.emit("server_status", {"connected": True, "info": info})
    for text in lines:                         # READY / MODE read during the handshake
        sio.emit("arduino_msg", {"data": text})

    # Stay alive. serial_reader/serial_write flag errors; silence means a dead link
    # (Wi-Fi dropped, car powered off) that TCP alone wouldn't notice for minutes.
    while True:
        time.sleep(0.5)
        with _lock:
            ok   = _ready and _ser is sock
            idle = time.time() - _last_rx
        if not ok:
            break
        if idle > LINK_SILENCE_S:
            print(f"[wifi] No data from R4 for {idle:.0f}s — reconnecting")
            break

    _close_ser()
    print("[wifi] R4 disconnected — retrying...")
    sio.emit("server_status", {"connected": False, "info": "Reconnecting…"})
    time.sleep(2)
    return True

def connection_manager():
    global _ready
    while True:
        try:
            # ── Try WiFi TCP first ────────────────────────────────────
            if any(_run_wifi(ip) for ip in find_r4_wifi()):
                continue

            # ── USB serial fallback ───────────────────────────────────
            port = find_arduino_port() if USB_FALLBACK else None
            if not port:
                print("[arduino] Not found via WiFi" + (" or USB" if USB_FALLBACK else "") + " — retrying in 3s")
                sio.emit("server_status", {"connected": False, "info": "R4 not found"})
                time.sleep(3)
                continue
            try:
                s = serial.Serial(port, BAUD_RATE, timeout=1, write_timeout=SOCK_TIMEOUT)
                time.sleep(2)   # the board resets when the port opens
            except Exception as e:
                print(f"[usb] Cannot open {port}: {e}")
                sio.emit("server_status", {"connected": False, "info": f"USB error on {port}"})
                time.sleep(3)
                continue
            info = f"USB — {port}"
            _adopt(s, "usb", info)
            serial_write(b"S\n")   # fresh link: start stopped
            print(f"[usb] Connected to R4 on {port}")
            sio.emit("server_status", {"connected": True, "info": info})

            while True:
                with _lock:
                    ok = _ready and _ser is s
                    if ok:
                        try:
                            s.in_waiting          # raises once the cable is pulled
                        except Exception:
                            _ready = ok = False
                if not ok: break
                time.sleep(0.5)

            _close_ser()
            print("[usb] Lost connection — retrying…")
            sio.emit("server_status", {"connected": False, "info": "Reconnecting…"})
            time.sleep(2)
        except Exception as e:   # never let the manager thread die
            print(f"[arduino] connection manager error: {e!r}")
            _close_ser()
            time.sleep(3)

# ═══════════════════════════════════════════════════════════════════════
#  ARDUINO READER — forwards R4 messages to browser via SocketIO
# ═══════════════════════════════════════════════════════════════════════
def serial_reader():
    global _last_rx
    buf, seen_id = b"", -1
    while True:
        with _lock:
            s    = _ser if (_ready and _ser is not None) else None
            mod  = _mode
            cid  = _conn_id
            seed = _rx_seed
        if not s:
            time.sleep(0.05)
            continue
        if cid != seen_id:                      # new connection: don't glue old partial lines on
            buf, seen_id = seed, cid
        try:
            if mod == "wifi":
                try:
                    raw = s.recv(1024)
                except socket.timeout:
                    continue                    # quiet for SOCK_TIMEOUT; manager judges liveness
                if not raw:
                    _mark_dead(s)               # peer closed
                    continue
            else:
                raw = s.read(s.in_waiting or 1) # blocks ≤1 s (serial timeout)
        except Exception:
            _mark_dead(s)
            time.sleep(0.05)
            continue
        if not raw:
            continue
        _last_rx = time.time()
        buf += raw
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            text = line.decode("utf-8", errors="ignore").strip()
            if text:
                sio.emit("arduino_msg", {"data": text})
        if len(buf) > RX_LINE_MAX:
            buf = b""

# ═══════════════════════════════════════════════════════════════════════
#  ESP32 READER — single connection to ESP32, fans out to all browsers
# ═══════════════════════════════════════════════════════════════════════
def _offer(q, item):
    """put_nowait that drops the oldest queued item instead of failing — a lagging
    browser gets the newest frames rather than being disconnected."""
    for _ in range(2):
        try:
            q.put_nowait(item)
            return
        except queue.Full:
            try: q.get_nowait()
            except queue.Empty: pass

def _mjpeg_part(frame: bytes) -> bytes:
    return (
        b"--frame\r\n"
        b"Content-Type: image/jpeg\r\n"
        b"Content-Length: " + str(len(frame)).encode() + b"\r\n"
        b"\r\n" + frame + b"\r\n"
    )

def _push_to_subs(part):
    """Send an MJPEG part (or the None end-of-stream sentinel) to every subscriber."""
    with _subs_lock:
        for q in _subs.values():
            _offer(q, part)

def esp32_reader():
    """Background thread: holds the single ESP32 HTTP connection and fans
    out decoded MJPEG frames to all browser subscriber queues."""
    global _cam_ok, _last_frame, _last_frame_ts, _esp32_reading
    while True:
        with _cam_lock:
            ok, ip = _cam_ok, _cam_ip

        if not ok:
            time.sleep(1)
            continue

        # Only bother opening the stream if at least one browser is watching
        with _subs_lock:
            has_subs = bool(_subs)
        if not has_subs:
            time.sleep(0.5)
            continue

        print(f"[camera] Opening ESP32 stream at {ip}")
        _esp32_reading = True
        resp = None
        try:
            resp = urllib.request.urlopen(f"http://{ip}/stream", timeout=CAM_READ_TIMEOUT)
            buf = b""
            while True:
                chunk = resp.read(8192)
                if not chunk:
                    break
                buf += chunk

                # Extract complete JPEG frames from the MJPEG stream
                while True:
                    s = buf.find(b'\xff\xd8')
                    if s < 0:
                        buf = buf[-1:]          # keep a possible half marker
                        break
                    e = buf.find(b'\xff\xd9', s + 2)
                    if e < 0:
                        buf = buf[s:]           # frame still arriving
                        break
                    frame = buf[s:e + 2]
                    buf = buf[e + 2:]

                    with _frame_lock:
                        _last_frame    = frame
                        _last_frame_ts = time.time()
                    _push_to_subs(_mjpeg_part(frame))

                if len(buf) > 500_000:  # safety valve
                    buf = b""

                # Stop reading if no subscribers remain
                with _subs_lock:
                    if not _subs:
                        break

        except Exception as e:
            print(f"[camera] stream lost: {e}")
            with _cam_lock:
                _cam_ok = False
            sio.emit("camera_status", {"online": False, "ip": ip})
        finally:
            _esp32_reading = False
            if resp is not None:
                try: resp.close()
                except Exception: pass
            # Signal all waiting subscribers that the stream ended
            _push_to_subs(None)

        time.sleep(2)   # brief pause before reconnecting

# ═══════════════════════════════════════════════════════════════════════
#  FLASK ROUTES
# ═══════════════════════════════════════════════════════════════════════
@app.errorhandler(413)
def too_large(_e):
    return jsonify({"error": "Request body too large"}), 413

@app.errorhandler(Exception)
def unhandled(e):
    """JSON errors for /api/*, normal pages elsewhere; never leak a traceback."""
    if isinstance(e, HTTPException):
        if request.path.startswith("/api/"):
            return jsonify({"error": e.description or e.name}), e.code
        return e
    print(f"[web] unhandled error on {request.path}: {e!r}")
    if request.path.startswith("/api/"):
        return jsonify({"error": "Internal server error"}), 500
    return Response("Internal server error", status=500)

@app.route("/")
def index():
    return render_template("index.html")

@app.route("/app")
def phone_app():
    return render_template("app.html")

@app.route("/static/<path:filename>")
def static_files(filename):
    return send_from_directory("static", filename)

@app.route("/camera/stream")
def camera_stream():
    """Subscribe to the fan-out MJPEG stream. Returns 503 when camera is
    offline so the browser <img> fires onerror and retries later."""
    with _cam_lock:
        ok = _cam_ok
    if not ok:
        return Response("Camera offline", status=503,
                        headers={"Cache-Control": "no-cache, no-store",
                                 "Retry-After": "5"})

    # Register a subscriber queue for this browser connection
    q   = queue.Queue(maxsize=SUB_QUEUE_LEN)   # small buffer — oldest frame dropped if browser lags
    sid = id(q)
    with _subs_lock:
        if len(_subs) >= MAX_STREAM_SUBS:
            return Response("Too many camera viewers", status=503,
                            headers={"Cache-Control": "no-cache, no-store",
                                     "Retry-After": "5"})
        _subs[sid] = q

    def generate():
        try:
            # Send the latest cached frame immediately so the image appears right away
            with _frame_lock:
                frame = _last_frame
            if frame:
                yield _mjpeg_part(frame)

            while True:
                try:
                    part = q.get(timeout=15)
                except queue.Empty:
                    break    # no data for 15 s — give up
                if part is None:
                    break    # sentinel: esp32_reader signalled end-of-stream
                yield part
        finally:
            with _subs_lock:
                _subs.pop(sid, None)

    return Response(stream_with_context(generate()),
                    content_type="multipart/x-mixed-replace;boundary=frame",
                    headers={"Cache-Control": "no-cache"})

@app.route("/camera/snapshot")
def camera_snapshot():
    """Return the most recent JPEG frame cached from the active stream.
    Never connects to the ESP32 directly — always serves from the fan-out cache."""
    with _frame_lock:
        frame, ts = _last_frame, _last_frame_ts
    if not frame:
        return Response("No frame available", status=503,
                        headers={"Cache-Control": "no-cache, no-store"})
    # AI Follow steers from this: a frozen frame must fail (the page treats !ok as "no frame"),
    # not be served as if it were live.
    if time.time() - ts > SNAPSHOT_MAX_AGE:
        return Response("Frame too old (camera stalled)", status=503,
                        headers={"Cache-Control": "no-cache, no-store", "Retry-After": "1"})
    return Response(frame, content_type="image/jpeg",
                    headers={"Cache-Control": "no-cache, no-store"})

@app.route("/vision-demo")
def vision_demo():
    return render_template("vision_demo.html")

# ── Claude Vision API ─────────────────────────────────────────────────
# Haiku: fast and cheap, right for live frames. Effort "low" keeps thinking short so
# replies stay quick; max_tokens leaves room for that thinking plus 2-3 sentences.
VISION_MODEL         = "claude-haiku-5-5"
VISION_MAX_TOKENS    = 1024
VISION_TIMEOUT_S     = 30.0   # per attempt; the SDK default (10 min) would pin a server thread
VISION_MAX_FRAME_AGE = 15.0   # don't describe a frame from a camera that went offline
VISION_MAX_INFLIGHT  = 2      # auto mode in several tabs shouldn't stack up paid requests
_MAX_KEY_LEN         = 256

_claude = None
_claude_lock = threading.Lock()
_vision_slots = threading.BoundedSemaphore(VISION_MAX_INFLIGHT)

def _make_claude(api_key=None):
    # api_key=None lets the SDK resolve credentials (ANTHROPIC_API_KEY, `ant auth login` profile…)
    return anthropic.Anthropic(api_key=api_key, timeout=VISION_TIMEOUT_S, max_retries=1)

def _get_claude():
    """Lazy-init the Anthropic client."""
    global _claude
    with _claude_lock:
        if _claude is None:
            _claude = _make_claude()
        return _claude

# System prompt cached across all analyze calls — won't change per request
_VISION_SYSTEM = (
    "You are the AI vision system of an autonomous robot car. "
    "You analyze live camera frames and describe what you see in 2-3 short sentences. "
    "Focus on: objects in the path, distances, potential obstacles, people, and environment. "
    "Be concise and action-oriented. Start directly with what you see — no preamble."
)

_NO_KEY_MSG = "No valid API key. Set ANTHROPIC_API_KEY or enter a key on the page."

def _same_site_only():
    """Refuse cross-site POSTs to endpoints that cost money or flood the LAN.
    Browsers only let a page send a custom header to another origin after a CORS
    preflight, which this server never approves, so requiring one blocks other
    websites while our own pages (which add it) work as before."""
    if request.headers.get("X-Robot-Car") != "1":
        return jsonify({"error": "Missing X-Robot-Car header."}), 403
    return None

@app.route("/api/vision/analyze", methods=["POST"])
def vision_analyze():
    """Grab the latest camera frame and send it to Claude for analysis."""
    if (refused := _same_site_only()):
        return refused
    if anthropic is None:
        return jsonify({"error": "The anthropic package is not installed (pip install anthropic)."}), 503

    with _frame_lock:
        frame, ts = _last_frame, _last_frame_ts
    if not frame:
        return jsonify({"error": "No camera frame available. Is the camera online?"}), 503
    if time.time() - ts > VISION_MAX_FRAME_AGE:
        return jsonify({"error": "No recent camera frame. Is the camera stream open?"}), 503

    if not _vision_slots.acquire(blocking=False):
        return jsonify({"error": "Vision is busy with another request. Try again in a moment."}), 429
    try:
        try:
            client = _get_claude()
        except anthropic.AnthropicError:
            return jsonify({"error": _NO_KEY_MSG}), 401
        image_b64 = base64.standard_b64encode(frame).decode("utf-8")

        response = client.messages.create(
            model=VISION_MODEL,
            max_tokens=VISION_MAX_TOKENS,
            output_config={"effort": "low"},
            system=[{
                "type": "text",
                "text": _VISION_SYSTEM,
                "cache_control": {"type": "ephemeral"}   # cache system prompt
            }],
            messages=[{
                "role": "user",
                "content": [
                    {
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": "image/jpeg",
                            "data": image_b64
                        }
                    },
                    {"type": "text", "text": "What do you see?"}
                ]
            }]
        )

        if response.stop_reason == "refusal":
            return jsonify({"error": "Claude declined to describe this frame."}), 502
        # Read by block type: responses can start with (empty) thinking blocks.
        text = "".join(b.text for b in response.content if b.type == "text").strip()
        if not text:
            return jsonify({"error": f"Claude returned no description (stop_reason: {response.stop_reason})."}), 502

        usage = response.usage
        return jsonify({
            "description": text,
            "model": response.model,
            "tokens": {
                "input": usage.input_tokens or 0,
                "output": usage.output_tokens or 0,
                "cache_read": getattr(usage, "cache_read_input_tokens", 0) or 0,
                "cache_write": getattr(usage, "cache_creation_input_tokens", 0) or 0,
            }
        })

    # Most specific first. Messages never include the key itself.
    except anthropic.AuthenticationError:
        return jsonify({"error": "Invalid API key. Set ANTHROPIC_API_KEY or enter a key on the page."}), 401
    except anthropic.PermissionDeniedError:
        return jsonify({"error": "This API key is not allowed to use the vision model."}), 403
    except anthropic.RateLimitError:
        return jsonify({"error": "Claude rate limit reached. Slow down auto mode and retry."}), 429
    except anthropic.BadRequestError as e:
        print(f"[vision] bad request: {e.message}")
        return jsonify({"error": "Claude rejected the request (bad image or parameters)."}), 502
    except anthropic.APIStatusError as e:
        print(f"[vision] API error {e.status_code}")
        return jsonify({"error": f"Claude API error ({e.status_code}). Try again shortly."}), 502
    except anthropic.APITimeoutError:
        return jsonify({"error": "Claude took too long to answer. Try again."}), 504
    except anthropic.APIConnectionError:
        return jsonify({"error": "Cannot reach the Claude API. Check this computer's internet connection."}), 502
    except anthropic.AnthropicError as e:
        print(f"[vision] {type(e).__name__}")
        return jsonify({"error": "Claude request failed. Try again."}), 502
    except TypeError as e:
        # The SDK raises TypeError when no credentials are configured at all.
        if "authentication" in str(e).lower():
            return jsonify({"error": _NO_KEY_MSG}), 401
        print(f"[vision] unexpected TypeError: {e}")
        return jsonify({"error": "Vision analysis failed on the server."}), 500
    except Exception as e:
        print(f"[vision] unexpected {type(e).__name__}: {e}")
        return jsonify({"error": "Vision analysis failed on the server."}), 500
    finally:
        _vision_slots.release()

@app.route("/api/vision/set-key", methods=["POST"])
def vision_set_key():
    """Set the Anthropic API key at runtime (session only — not persisted, never logged)."""
    global _claude
    if anthropic is None:
        return jsonify({"error": "The anthropic package is not installed (pip install anthropic)."}), 503
    data = request.get_json(silent=True)
    key = data.get("key") if isinstance(data, dict) else None
    key = key.strip() if isinstance(key, str) else ""
    if (not key.startswith("sk-ant") or len(key) > _MAX_KEY_LEN
            or not re.fullmatch(r"[A-Za-z0-9_\-]+", key)):
        return jsonify({"error": "Invalid key format"}), 400
    with _claude_lock:
        _claude = _make_claude(key)
    print("[vision] API key updated")   # deliberately not the key, nor any part of it
    return jsonify({"ok": True})

@app.route("/api/connection", methods=["GET"])
def get_connection():
    ready, _ = _status_info()
    return jsonify({"connected": ready})

@app.route("/api/camera/ip", methods=["POST"])
def set_camera_ip():
    """Manually set the camera IP, e.g. POST {"ip": "172.20.10.5"}"""
    global _cam_ip, _cam_ok
    data = request.get_json(silent=True)
    ip = data.get("ip") if isinstance(data, dict) else None
    ip = ip.strip() if isinstance(ip, str) else ""
    if not ip:
        return jsonify({"error": "missing ip"}), 400
    try:
        # A bare IPv4 address only: it is pasted into http://{ip}/stream, so anything
        # else (hostnames, paths, ports) would let a request point the server elsewhere.
        ip = str(ipaddress.IPv4Address(ip))
    except ValueError:
        return jsonify({"error": "invalid ip (expected IPv4 like 172.20.10.5)"}), 400
    with _cam_lock:
        _cam_ip = ip
        _cam_ok = False   # trigger reconnect
    print(f"[camera] IP manually set to {ip}")
    sio.emit("camera_status", {"online": False, "ip": ip})
    return jsonify({"ok": True, "ip": ip})

@app.route("/api/camera/scan", methods=["POST"])
def scan_camera():
    """Trigger a full LAN scan for the ESP32 camera."""
    if (refused := _same_site_only()):
        return refused
    if _scan_lock.locked():
        return jsonify({"ok": True, "msg": "Scan already running"})
    threading.Thread(target=_full_scan, daemon=True).start()
    return jsonify({"ok": True, "msg": "Scan started"})

@sio.on("command")
def handle_command(data):
    cmd = data.get("cmd") if isinstance(data, dict) else None
    # Single chars, "W090"-style params, "PF" heartbeats: short printable ASCII only.
    # Rejecting CR/LF also stops one message from smuggling several commands in.
    if isinstance(cmd, str) and _CMD_RE.fullmatch(cmd):
        serial_write((cmd + "\n").encode())

# Dead-man stop for pages that send no heartbeat (the desktop panel): when the last
# browser goes away, the car is told to stop. Modes are left alone. The phone app also
# heartbeats, so the firmware stops on its own too; this just makes it immediate.
_clients      = set()
_clients_lock = threading.Lock()

@sio.on("disconnect")
def on_disconnect(*_reason):
    with _clients_lock:
        _clients.discard(request.sid)
        last = not _clients
    if last and serial_write(b"S\n"):
        print("[web] last browser disconnected — sent stop")

@sio.on("connect")
def on_connect():
    with _clients_lock:
        _clients.add(request.sid)
    ready, info = _status_info()
    emit("server_status", {"connected": ready, "info": info if ready else "Looking for Arduino…"})
    with _cam_lock:
        ok, ip = _cam_ok, _cam_ip
    emit("camera_status", {"online": ok, "ip": ip})

# ═══════════════════════════════════════════════════════════════════════
#  CAMERA DISCOVERY — scans LAN for ESP32, emits camera_status via socket
# ═══════════════════════════════════════════════════════════════════════
def _probe(ip, timeout=3.0):
    """TCP-only probe — never steals the ESP32's single HTTP connection."""
    try:
        sock = socket.create_connection((ip, 80), timeout=timeout)
        sock.close()
        return True
    except Exception:
        return False

def _probe_scan(ip, timeout=0.6):
    """Full HTTP probe used ONLY during LAN scanning.
    Reads just the response headers to confirm it's an MJPEG camera."""
    try:
        sock = socket.create_connection((ip, 80), timeout=timeout)
    except Exception:
        return False
    data = b""
    try:
        sock.settimeout(1.5)
        sock.sendall(
            b"GET /stream HTTP/1.1\r\nHost: " + ip.encode() +
            b"\r\nConnection: close\r\n\r\n"
        )
        while len(data) < 1024:
            chunk = sock.recv(256)
            if not chunk:
                break
            data += chunk
            if b"\r\n\r\n" in data:
                break
    except Exception:
        pass
    finally:
        try: sock.close()
        except Exception: pass
    text = data.decode("utf-8", errors="ignore").lower()
    return "http/" in text and "multipart" in text

def _local_subnet():
    """Return the x.x.x. prefix of the machine's outbound interface."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))   # picks the route; sends nothing
            return ".".join(s.getsockname()[0].split(".")[:3]) + "."
    except Exception:
        return None

def _full_scan():
    """Scan every interface's subnet for the ESP32 camera. Updates _cam_ip/_cam_ok.
    Only one scan runs at a time; a second caller returns False immediately."""
    global _cam_ip, _cam_ok
    if not _scan_lock.acquire(blocking=False):
        return False
    try:
        # Collect all local subnets
        prefixes = set()
        try:
            import netifaces
            for iface in netifaces.interfaces():
                addrs = netifaces.ifaddresses(iface).get(netifaces.AF_INET, [])
                for a in addrs:
                    ip = a.get('addr','')
                    if ip.startswith(('127.','169.254.')): continue
                    prefixes.add('.'.join(ip.split('.')[:3]) + '.')
        except Exception:
            # fallback — just use current outbound interface
            p = _local_subnet()
            if p: prefixes.add(p)

        for prefix in sorted(prefixes):
            print(f"[camera] Scanning {prefix}0/24…")
            results = []
            results_lock = threading.Lock()
            threads = []
            def check(ip):
                if _probe_scan(ip):
                    with results_lock:
                        results.append(ip)
            for i in range(1, 255):
                t = threading.Thread(target=check, args=(f"{prefix}{i}",), daemon=True)
                threads.append(t); t.start()
            deadline = time.time() + 4
            for t in threads: t.join(timeout=max(0.0, deadline - time.time()))
            if results:
                found_ip = results[0]
                with _cam_lock:
                    _cam_ip = found_ip
                    _cam_ok = True
                print(f"[camera] Found ESP32 at {found_ip}")
                sio.emit("camera_status", {"online": True, "ip": found_ip})
                return True
        return False
    finally:
        _scan_lock.release()

def camera_discovery():
    global _cam_ok
    # Always do a full scan on startup to find camera regardless of config IP
    print("[camera] Startup scan — looking for ESP32 on all subnets…")
    _full_scan()

    while True:
        try:
            # Don't probe while esp32_reader has an active HTTP connection
            if _esp32_reading:
                time.sleep(5)
                continue

            with _cam_lock:
                ip = _cam_ip
            if _probe(ip):
                with _cam_lock:
                    was_ok = _cam_ok
                    _cam_ok = True
                if not was_ok:
                    print(f"[camera] Online at {ip}")
                    sio.emit("camera_status", {"online": True, "ip": ip})
                time.sleep(20)   # long rest — esp32_reader will reconnect as needed
                continue

            # Camera gone — scan the LAN for it (parallel, one scan at a time)
            with _cam_lock:
                was_ok = _cam_ok
                _cam_ok = False
            if was_ok:
                print(f"[camera] Offline — scanning LAN…")
                sio.emit("camera_status", {"online": False, "ip": ip})
            if not _full_scan():
                time.sleep(15)   # each sweep sends a GET to every host; don't hammer the LAN
        except Exception as e:   # never let discovery die
            print(f"[camera] discovery error: {e!r}")
            time.sleep(10)

# ═══════════════════════════════════════════════════════════════════════
#  MAIN
# ═══════════════════════════════════════════════════════════════════════
if __name__ == "__main__":
    threading.Thread(target=connection_manager, daemon=True).start()
    threading.Thread(target=serial_reader,      daemon=True).start()
    threading.Thread(target=camera_discovery,   daemon=True).start()
    threading.Thread(target=esp32_reader,       daemon=True).start()

    host = os.environ.get("ROBOT_CAR_HOST", "0.0.0.0")
    print(f"[web] Control panel → http://localhost:{WEB_PORT}")
    if host == "0.0.0.0":
        try:
            _s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            _s.connect(("8.8.8.8", 80))   # picks the LAN interface; sends nothing
            print(f"[web] Phone app     → http://{_s.getsockname()[0]}:{WEB_PORT}/app")
            _s.close()
        except OSError:
            print(f"[web] Phone app     → http://<this-mac-ip>:{WEB_PORT}/app")
    print(f"[web] Car: {R4_IP}:{R4_TCP_PORT}" + (" (+ LAN scan)" if R4_SCAN else "") +
          (f", USB fallback {SERIAL_PORT} @ {BAUD_RATE} baud" if USB_FALLBACK else ", USB fallback off"))
    print(f"[web] Camera expected at {_cam_ip} (auto-scan enabled)")
    # debug stays off: the Werkzeug debugger allows code execution and this listens on the LAN.
    # allow_unsafe_werkzeug only permits the threaded dev server; it does not enable debug.
    sio.run(app, host=host, port=WEB_PORT, debug=False, use_reloader=False,
            allow_unsafe_werkzeug=True)
