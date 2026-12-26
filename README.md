# Robot Car

A Wi-Fi robot car built on the Arduino UNO R4 WiFi. Drive it from a browser or an iPhone app, or let it drive itself.

## Features

- **Driving modes:** manual, obstacle avoidance, line following, object following, radar, fast scan and cop mode
- **Safety:** detects table edges, blocks driving forward into close objects, and stops if the phone app loses its connection
- **Web control panel** with live distance readings and an optional ESP32 camera stream
- **iPhone app** in SwiftUI, with sensor readings, live tuning and recorded runs
- **Simulator** for trying the controls without the car

## Hardware

- Arduino UNO R4 WiFi
- TB6612FNG motor driver and motors
- Ultrasonic distance sensor on a servo
- Three line sensors
- IR receiver
- ESP32 camera (optional; its firmware isn't included here)

| Part | Pins |
| --- | --- |
| Motor driver | PWMA 5, PWMB 6, AIN 7, BIN 8, STBY 3 |
| Servo | 10 |
| Ultrasonic sensor | TRIG 13, ECHO 12 |
| IR receiver | 9 |
| Line sensors | left A2, middle A1, right A0 |

## Try it without the car

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r web/requirements.txt
python3 web/mock_car.py
```

In a second terminal:

```bash
source .venv/bin/activate
ROBOT_CAR_IP=127.0.0.1 ROBOT_CAR_USB=0 python3 web/server.py
```

Open <http://localhost:8080> for the control panel, or <http://localhost:8080/app> for the phone version.

## Set up the car

1. Install [PlatformIO](https://platformio.org/).
2. Copy `include/wifi_secrets.example.h` to `include/wifi_secrets.h` and add your Wi-Fi details.
3. Connect the Arduino by USB and run `pio run -e r4wifi -t upload`.
4. Run `pio device monitor` to see the car's IP address.
5. Start the server with that address: `ROBOT_CAR_IP=<car address> python3 web/server.py`

Lift the wheels off the ground the first time you test it. Line sensors vary, so you may need to adjust the line and edge thresholds for your floor.

The control panel has no password. Only use it on a network you trust.

## Other ways to drive

- **iPhone (iOS 17+):** open `ios_app/RobotCar.xcodeproj` in Xcode, then choose your own team and bundle identifier.
- **Keyboard over USB:** run `pip install pyserial pynput`, then `python3 keyboard_control.py`.

## Optional extras

- Set `ANTHROPIC_API_KEY` to use the AI camera page at `/vision-demo`.
- Add your own `web/static/siren.mp3` for a browser siren in cop mode.

## License

The code is under the [MIT License](LICENSE). The iPhone app includes the YOLOv3-Tiny model by Joseph Redmon and Ali Farhadi, which has its own [license](https://github.com/pjreddie/darknet/blob/master/LICENSE).
