# Cutter bring-up: where we are and what's next

Last updated 2026-12-08. For whoever picks up the Rev 3 cutter board + Bluetooth work.

## Where things stand

- **Guard control merged (2026-12-08, compiled, not yet run on the board):** the team's guard firmware
  (Hall zeroing, 12.7–44.45 mm, 1178 counts/mm, "every length change ends moving out") now runs inside
  `hairbarbot_handheld.ino`, step by step from the control tick, so Bluetooth, the IMU stream and STOP keep
  working during moves. The Hall sensor isn't wired yet, so `HALLMODE` is 0: HOME pushes into the 1/2"
  hard stop, and shorter lengths go in past the target, then out. The guard controls and the caliper tests
  moved to BarBot's new **Guard** tab; the Cutter Track view slides the 3D guard to the reported length.
  **IMU dropouts during motor moves: solved 2026-12-08.** The BNO055 kept resetting itself while the
  motor ran (status idle, CONFIG mode, ~0.65 s reboot). Cause: noise on its **RST wire (IO33)**. With RST
  unplugged (the Adafruit board pulls RST high itself): zero dropouts over HOME + 4 moves and 100 % / 60 %
  pulses. Leave RST unwired. Also added: 4.7 kΩ pull-ups on SDA/SCL (fixed failed bus reads), 100 nF across
  the motor. Ruled out on the way: I²C speed, start-up surge (soft start), PWM switching.
  Their test data (Dec 7) showed the first move after HOME ~2.6 mm short and ~1 mm lost per reversal:
  run the Guard tab's displacement test and apply the suggested **BACKLASH** until the Hall sensor is wired.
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
  - **Counts per mm** is now 1178 (the team's caliper test, Dec 7; saved under a new key, so the old
    placeholder 100 is ignored). Check it with the Guard tab's displacement test.
  - **IMU (BNO055, I²C) is wired** (schematic Rev 4) and the firmware streams it (`IM` lines, ~100/s,
    Bluetooth) for the Cutter Track IMU fusion. **Not yet run on the board** (compiled only, 2026-12-07).
  - **Force sensors aren't wired yet**, so the planned scalp-contact constraint is deferred.
  - **HairBarbot user app** still has the placeholder Connect button. Only swap in the real link
    after the test app works (plan: `~/.claude/plans/hi-claude-i-have-swirling-frost.md`, Step 3, on
    Bryson's Mac).

## Hardware facts learned the hard way

- Pins come from the **Rev 3 schematic** (table in README section 2), not the older stepper design.
- Motor: **+ power = guard out (longer)**. The raw encoder counts **down** going out, so the firmware
  flips it (`ENC_DIR = -1`). With this backwards, the controller once ran the nut off the lead screw.
  The WRONG_WAY fault now catches that. Keep it.
- Flashing only works at the slow upload speed (see below).

## Next steps (in order)

1. **Check the mechanics** after the nut came off: lead screw, nut, motor mount.
2. **Flash the merged firmware**, 12 V on the DC jack. Over USB: `D 40 200` must move the guard out and
   the encoder count up (else flip `ENC_DIR`/`MOTOR_DIR`). `STATUS` must not move anything.
3. **Home:** Guard tab → **Home** (or `HOME`), needed after every power-up: 1 mm out, creep into the
   1/2" stop at 35 %, back off to 12.9 mm. If it can't, it faults (HOME_NO_MOTION / STALL) instead of
   pushing harder. Manual homing (`H M`, `J`, `H 1`) is the fallback. **Never drive the guard into the
   stop with motor tests at high power: it jams the screw** (happened 2026-12-08). Lengths stop at 13.2 mm.
4. **Lengths:** tap 1", then 3/4": the second must go in past 3/4" and come back out. Check with calipers.
   STOP in the middle of a move must stop it at once. (Done over USB 2026-12-08: 25.43, 19.03–19.10 mm by
   the encoder; STOP stopped at once. Calipers still to do.)
   Wiring lessons: jumper plugs in the M0 screw terminal made no contact (use bare wire), and after any
   rewiring check the direction with one short pulse each way (+ must count up).
5. **Displacement test** (Guard tab, `5 5 5 -3 -3 4 4`): apply the suggested slack (BACKLASH) and,
   if it suggests one, the counts per mm. Then a **length sequence** to check repeatability.
6. **If it faults or hunts back and forth**, tune at the top of the firmware: `KP` (power per mm of
   error), `PWM_MIN`, `STOP_PCT` (push into the hard stop), `DEADBAND_MM`, `STEP_TIMEOUT_MS`.
7. **When the Hall sensor is wired:** `HALLMODE 1`, `HALLCAL`, then `ZERO`, measure the guard with
   calipers and set `TRIGLEN`. Repeat steps 4–5.
8. **IMU bring-up:** flash, then over USB expect `OK IMU started` within ~1 s. Send `IMU 1` and check
   `IM` lines arrive (~100/s) and the quaternion changes as you turn the cutter; `IMU 0` to stop. Hold
   it still, then rest it in ~6 orientations until the Cutter tab shows gyro 3/3 and accel 3/3, then
   **Save IMU calibration (IC)**. In Cutter Track: Settings → **Calibrate IMU** (the mount).
9. Run the link tests in the plan and log results in `docs/ios-test-log.md`.
10. Then: the HairBarbot user app (Step 3 of the plan), and later moving the "brain" to the phone.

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
  opposite to the power), `MOVE_TIMEOUT` (one step powered for 20 s), `STOP_CMD`.
- Unplug motor power if anything moves unexpectedly. The firmware never moves the motor at power-up.
