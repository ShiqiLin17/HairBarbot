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
- **Final wiring (Dec 2026):** BarBotSchematicV3 plus Carlos's additions in
  [`firmware/hairbarbot_guard/README.md`](firmware/hairbarbot_guard/README.md) ("V4"): the IMU is now a **BNO055 on
  I2C**, not the schematic's BNO085 on SPI. Board: **Maker-ESP32** (classic ESP32-WROOM-32, onboard motor driver).
- **[`firmware/hairbarbot_guard/`](firmware/hairbarbot_guard/README.md) is the team's current, tested guard firmware**
  (Carlos, PlatformIO): Hall zeroing before every length change, 4x hardware encoder counting (about 1178 counts/mm),
  BNO055 head location, Python tools. Its pins and settings win over the other firmware folders.
- **[`firmware/hairbarbot_handheld/`](firmware/hairbarbot_handheld/hairbarbot_handheld.ino)** is the main cutter
  firmware (the apps' serial and Bluetooth protocol, `pc/serial_link.py`), on the hairbarbot_guard pins and settings.
  **Homing decision (Dec 2026):** Hall HOME (in to the magnet, out to the release) once at power-up with the user's
  consent, no re-zero between lengths, re-home only after `EVT REHOME`; HOME is refused while a force pad is pressed.
  Don't bring back Carlos's per-change re-zero or LIFTWAIT (`firmware/hairbarbot_handheld_carlos/`, a reference copy).
- **`firmware/guard_test_maker_esp32/`** is the earlier breadboard bench test.
- Pins: motor Motor1 IO13 / IO27 (`MOTOR_REVERSED = false` in hairbarbot_guard); encoder C1 IO26, C2 IO25; Hall sensor
  OUT on IO35 from 3.3 V (magnet on the guard, sensor on a fixed part, 1–3 mm apart at the shortest length); force
  pads (seen from the front) IO36 bottom left of center, IO34 bottom right of center, IO39 top center; BNO055 SDA IO21, SCL IO22, RST IO33, INT IO14 (wired, unused), ADR/PS0/PS1 to GND
  (I2C 0x28), Vin 3.3 V; onboard LED IO16. Motor power: 6 V adapter on the DC jack (6–16 V).
- CAD and print files of the final D2.2 build: [`cad/d22_final/`](cad/d22_final/README.md).
- **Not in the schematic yet:** trigger, E-stop, clipper relay (firmware pins are -1; the LED shows "OK to cut").
- Guard range for now: **about 13–25 mm** (`GUARD_MIN`/`GUARD_MAX` in both `pc/config.py` and the firmware).
  Write guard lengths as approximate values, never as exact unit conversions like 12.7 or 44.45 mm
  (Prof. Sebesta's feedback).
