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

## Hardware: what has been tested
- **[`firmware/guard_test_maker_esp32/`](firmware/guard_test_maker_esp32/guard_test_maker_esp32.ino) is a bench
  test, not the haircutting code.** The team used it (Dec 2026) to get the guard mechanism moving on a breadboard:
  it homes, moves and reports the guard from serial commands, and reads the force sensors. It has no location,
  hairstyle or clipper logic; that lives in `pc/` and `firmware/hairbarbot_handheld/`.
- Its **board, pins, motor direction and encoder setup are the ones verified on real hardware**, so when the
  full firmware disagrees with it on those, the bench test is right and the full firmware needs updating.
- Board: **Maker-ESP32** (classic ESP32-WROOM-32, onboard motor driver), Arduino board "ESP32 Dev Module".
  Pins follow Kirsten's "BarBot Cutter Electronics" schematic (BarBotSchematicV3).
- Guard drive: **D2.2 screw drive** (Anreak N20 12 V 1000 rpm, M4 lead screw, Hall encoder C1/C2) on Motor1:
  IN1 = IO13, IN2 = IO27, `MOTOR_REVERSED = true`. Encoder C1 = IO26, C2 = IO25 (quadrature). Home switch = IO32.
  Force sensors: top-left IO36 (TOUCH1), bottom-right IO39 (TOUCH2). BNO085 IMU on **SPI** (SCK 18, MISO 19,
  MOSI 23, CS 5, INT 14, RST 33). Motor power from the DC jack (12 V for the N20).
- Guard range for now: **max 25 mm, no lower limit**. Write guard lengths as approximate values (e.g. "about 13 mm"),
  never as exact unit conversions like 12.7 or 44.45 mm (Prof. Sebesta's feedback).
- **Not yet updated to this hardware:** the full firmware `firmware/hairbarbot_handheld/` and `firmware/bench_test/`
  (still XIAO ESP32-S3, BNO085 on I2C), the guard range in `pc/config.py`, and the README/build book hardware sections.
