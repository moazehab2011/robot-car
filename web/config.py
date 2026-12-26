# ── Fill in after programming the ESP32-CAM ──────────────────────────
# Open Serial Monitor @ 115200 baud right after upload to see the IP.
import os

# Environment variables override these for a one-off run, no edit needed:
#   ROBOT_CAR_CAM_IP=172.20.10.5 ROBOT_CAR_WEB_PORT=8092 python3 server.py
ESP32_IP      = os.environ.get("ROBOT_CAR_CAM_IP", "172.20.10.2")
CAMERA_URL    = f"http://{ESP32_IP}/stream"    # MJPEG live stream
SNAPSHOT_URL  = f"http://{ESP32_IP}/snapshot"  # single JPEG for AI

# Legacy (no longer used — kept for reference)
# SERIAL_PORT = "/dev/cu.usbserial-1140"
# BAUD_RATE   = 9600

try:
    WEB_PORT  = int(os.environ.get("ROBOT_CAR_WEB_PORT", "8080"))
except ValueError:
    WEB_PORT  = 8080
