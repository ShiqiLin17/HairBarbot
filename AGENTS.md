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
- **Wiring source of truth:** the team's KiCad schematic "BarBot Cutter Electronics" (BarBotSchematicV3, Nov 27,
  in the team's Google Drive "Wiring Plan" folder). Board: **Maker-ESP32** (classic ESP32-WROOM-32, onboard motor
  driver), Arduino board "ESP32 Dev Module".
- **[`firmware/guard_test_maker_esp32/`](firmware/guard_test_maker_esp32/guard_test_maker_esp32.ino) is a bench
  test, not the haircutting code.** The team used it (Dec 2026) to get the guard mechanism moving on a breadboard.
  Its board, pins, motor direction, encoder and homing are verified on real hardware.
- **[`firmware/hairbarbot_handheld/`](firmware/hairbarbot_handheld/hairbarbot_handheld.ino) is the full firmware**
  for a haircut. It uses the same guard pins/settings as the bench test plus the IMU, force pads, clipper permit and
  the serial protocol `pc/serial_link.py` expects. Keep the two in step.
- Pins: motor Motor1 IN1 = IO13, IN2 = IO27, `MOTOR_REVERSED = true`; encoder C1 = IO26, C2 = IO25; home = Waveshare Hall
  Sensor module (49E + LM393) DOUT on IO35, powered from 3.3 V (magnet on the guard, `HOME_PIN = 35`, `HOME_ACTIVE_LOW`); force sensors TOUCH1 IO36, TOUCH2 IO39, TOUCH3 IO34; BNO085 on SPI
  (SCK 18, MISO 19, MOSI 23, CS 5, INT 14, RST 33); onboard LED IO16. Motor power: 6 V adapter on the DC jack (6–16 V).
- **Not in the schematic yet:** trigger, E-stop, clipper relay (firmware pins are -1; the LED shows "OK to cut").
- Guard range for now: **about 13–25 mm** (`GUARD_MIN`/`GUARD_MAX` in both `pc/config.py` and the firmware).
  Write guard lengths as approximate values, never as exact unit conversions like 12.7 or 44.45 mm
  (Prof. Sebesta's feedback).
