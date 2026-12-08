# Cutter bring-up: where we are and what's next

Last updated 2026-12-07. For whoever picks up the Rev 3 cutter board + Bluetooth work.

## Where things stand

- **Firmware** (`firmware/hairbarbot_handheld/hairbarbot_handheld.ino`) is ported to the **Rev 3 board**
  (Maker-ESP32: DC motor + encoder, BNO055 over I²C, 3 force sensors). It talks over **USB and Bluetooth**
  (`HairBarbot-8252`) with the same text commands. The full command list is at the top of the file.
- **BarBot test app → Cutter tab** (`ios/BarBot/BarBot/CutterTestView.swift`, link code in
  `ios/BarBot/Shared/CutterLink.swift`) connects over Bluetooth and has: live readings, homing, length,
  motor test, counts-per-mm setup, STOP, link check and a console. Bluetooth link measured at 50 status
  lines/s, longest gap 75 ms.
- **Working:** Bluetooth + USB, motor moves, encoder direction fixed, safety faults (STALL, WRONG_WAY,
  MOVE_TIMEOUT, STOP).
- **Not done yet:**
  - **Counts per mm not measured.** It's still the placeholder 100. The real value is probably in the
    thousands: the whole lead screw was about 190,000 counts.
  - **Homing faults.** Most likely because of the placeholder above: a 0.05 mm "close enough" window
    is only ~5 counts at 100 counts/mm, so the motor overshoots back and forth until a fault trips.
    Check the console for which FAULT it was.
  - **IMU (BNO055, I²C) is wired** (schematic Rev 4) and the firmware streams it (`IM` lines, ~100/s,
    Bluetooth) for the Cutter Track IMU fusion. **Not yet run on the board** (compiled only, 2026-12-07).
  - **Force sensors aren't wired yet**, so the planned scalp-contact constraint is deferred.
  - **HairBarbot user app** still has the placeholder Connect button. Only swap in the real link
    after the test app works (plan: `~/.claude/plans/hi-claude-i-have-swirling-frost.md`, Step 3, on
    Bryson's Mac).

## Hardware facts learned the hard way

- Pins come from the **Rev 3 schematic** (table in README section 2), not the older stepper design.
- Motor: **+ power = rollers out (longer)**. The raw encoder counts **down** going out, so the firmware
  flips it (`ENC_DIR = -1`). With this backwards, the controller once ran the nut off the lead screw.
  The WRONG_WAY fault now catches that. Keep it.
- Flashing only works at the slow upload speed (see below).

## Next steps (in order)

1. **Check the mechanics** after the nut came off: lead screw, nut, motor mount.
2. **Measure counts per mm** (Cutter tab → Motor test): run +40 %, 200 ms. Note the encoder change,
   measure how far the rollers moved with calipers, and divide counts by mm. Repeat 3–5 times and
   average. Enter it under **Setup → Counts per mm → Set (K)**. It's saved on the board.
3. **Home:** Start homing (drives out ~3 mm), jog In until the rollers are at the shortest position,
   then tap **This is the shortest**. State should become **Ready**.
4. **Length:** send a few lengths (10, 30, 60 mm) and check each with calipers.
5. **If it still faults or hunts back and forth**, tune at the top of the firmware: `KP` (power per mm
   of error), `PWM_MIN` (least power that moves it), `DEADBAND_MM` (close enough), `MOVE_TIMEOUT_MS`.
6. **IMU bring-up:** flash, then over USB expect `OK IMU started` within ~1 s. Send `V 1` and check
   `IM` lines arrive (~100/s) and the quaternion changes as you turn the cutter; `V 0` to stop. Hold
   it still, then rest it in ~6 orientations until the Cutter tab shows gyro 3/3 and accel 3/3, then
   **Save IMU calibration (C)**. In Cutter Track: Settings → **Calibrate IMU** (the mount).
7. Run the link tests in the plan and log results in `docs/ios-test-log.md`.
8. Then: the HairBarbot user app (Step 3 of the plan), and later moving the "brain" to the phone.

## How to build and flash

```bash
brew install arduino-cli
arduino-cli core install esp32:esp32
arduino-cli lib install NimBLE-Arduino ESP32Encoder
cd firmware/hairbarbot_handheld
arduino-cli compile --fqbn esp32:esp32:esp32 .
arduino-cli upload  --fqbn esp32:esp32:esp32:UploadSpeed=115200 -p /dev/cu.usbserial-XXXX .
```

**iPhone:** open `ios/BarBot/BarBot.xcodeproj`, pick the **BarBot** scheme and your phone, then ⌘R.
If iOS says the app isn't trusted: Settings → General → VPN & Device Management → Trust.

## If something goes wrong

- **STOP** (red button, or `S`) turns the motor off at once. **Reset fault** (`R`) clears it.
- The FAULT reason is in the console: `STALL` (powered but not moving), `WRONG_WAY` (encoder moves
  opposite to the power), `MOVE_TIMEOUT` (5 s without reaching the target), `STOP_CMD`.
- Unplug motor power if anything moves unexpectedly. The firmware never moves the motor at power-up.
