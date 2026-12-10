# Notes for AI agents working in this repo

Start with [README.md](README.md) for how the hardware, PC controller and iPhone app fit together.

## UI and visual work
- **User-facing app (any platform):** follow [`design/README.md`](design/README.md) and
  [`design/style-guide.md`](design/style-guide.md). Take colors and sizes from the generated files
  (`design/ios/BrandColors.swift`, `design/web/tokens.css`), never from hex values in prose.
  The app icon is in `design/ios/AppIcon.appiconset/`.
- **Changing a color:** edit `design/tokens.json`, then run `python3 design/build_tokens.py`.
- **Red is reserved for safety** (stop or blade off). Never use it as a brand or accent color.
- **`ios/BarBot/` is the developer test app.** Don't apply the brand style there unless you're asked to.

## Hardware
- **Board, Rev 8 (Dec 10 2026):** a **Freenove ESP32-WROOM** board in the **Freenove breakout**
  + a **TB6612FNG** breakout for the guard motor (channel A; STBY and PWMA tied to 3.3 V). It's the same chip as the
  old Maker-ESP32, so the signal pins are the Rev 4 ones. One 12 V adapter (~12.6 V) splits at a screw-terminal
  barrel adapter: one lead to the breakout's DC jack (5V0 + 3V3 rails, 3V3 0.5 A max), one to TB6612 VM (100 µF).
  USB is for uploading only: unplug the 12 V while USB is in. (The Maker-ESP32 and the Rev 5 ESP32-S3 UNO were both
  burned by a bad power dongle.) Schematic "BarBot Cutter Electronics" Rev 8.
- **[`firmware/hairbarbot_handheld/`](firmware/hairbarbot_handheld/hairbarbot_handheld.ino)** is the main cutter
  firmware (the apps' serial and Bluetooth protocol, `pc/serial_link.py`), set up for Rev 8.
  Build: `arduino-cli compile --fqbn esp32:esp32:esp32 .`, upload with `:UploadSpeed=115200`. Its motor powers were tuned at 6 V;
  `MOTOR_SCALE` (6 / 12.6) keeps them the same on the 12 V supply, and `MAX_DUTY` 242 caps the motor at 12 V.
- **[`firmware/hairbarbot_guard/`](firmware/hairbarbot_guard/README.md)** (Carlos, PlatformIO) is where the guard
  control was developed and tested (Hall zeroing, 4x encoder counting, about 1178 counts/mm, Python tools). Its pins
  match Rev 8, but it drives the motor for the Maker-ESP32's onboard driver at 6 V (not scaled for 12 V).
  **Homing decision (Dec 2026):** Hall HOME (in to the magnet, out to the release) once at power-up with the user's
  consent, no re-zero between lengths, re-home only after `EVT REHOME`; HOME is refused while a force pad is pressed.
  Don't bring back Carlos's per-change re-zero or LIFTWAIT (`firmware/hairbarbot_handheld_carlos/`, a reference copy).
- **`firmware/guard_test_maker_esp32/`** is the earlier breadboard bench test (old board).
- Pins (Rev 8, IO numbers on the Freenove breakout's INNER row): TB6612 AIN1 IO13, AIN2 IO27; encoder C1 IO26,
  C2 IO25 (3.3 V); BNO055 SDA IO14, SCL IO33 (left side of the breakout; not IO21/22; IO32 is held low on the current board), ADR/PS0/PS1 to GND (I2C 0x28), Vin 3.3 V,
  4.7 kΩ pull-ups on SDA/SCL, RST and INT UNWIRED (a RST wire picked up motor noise and reset the IMU); Hall sensor OUT on IO35 (A1104 on 5V0, 10k pull-up to 3.3 V; magnet on the guard, sensor on
  a fixed part, 1–3 mm apart at the shortest length); force pads (seen from the front) TOUCH1 IO36 bottom left of
  center, TOUCH2 IO39 top center, TOUCH3 IO34 bottom right of center. Never connect IO6–11 (flash) or IO16/17
  (PSRAM); keep the boot pins IO0/2/12/15 empty.
- CAD and print files of the final D2.2 build: [`cad/d22_final/`](cad/d22_final/README.md).
- **Not in the schematic yet:** trigger, E-stop, clipper relay (firmware pins are -1; the LED shows "OK to cut").
- Guard range for now: **about 13–25 mm** (`GUARD_MIN`/`GUARD_MAX` in both `pc/config.py` and the firmware).
  In Hall mode the firmware's real shortest length is the measured zero + 0.5 mm (about 15.6 mm with the
  default zero), so the HairBarbot app raises a style's shorter parts to that (it reads it from the `GS` line).
- **Haircuts run on the phone** (HairBarbot over Bluetooth: `HaircutSession`, logic in the `HaircutControl`
  package in `ios/CutterFusion/`). The style map must match `pc/styles.py`: after changing the Python styles,
  run `python3 tools/style_golden.py` and `swift test` in `ios/CutterFusion`.
  Write guard lengths as approximate values, never as exact unit conversions like 12.7 or 44.45 mm
  (Prof. Sebesta's feedback).
