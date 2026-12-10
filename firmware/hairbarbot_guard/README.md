# HairBarbot guard: Hall zeroing + IMU location

Two parts:

- `platformio.ini` + `src/main.cpp`: PlatformIO project for the Maker-ESP32. Every length change first zeroes on a Hall sensor, then moves out to the new length. The BNO055 (I2C, IMUPLUS mode) records the forehead pose at power-up.
- `hairbarbot_serial.py`: talks to the board over USB.
  - Shows where on the head the Flowbee is, using the IMU.
  - Runs length sequences.
  - Runs a side / top / back haircut on its own.

## Why zero every time

The encoder counts motor turns, not guard position, and the nut has some slack in the guard, so the guard lags
the screw when the screw reverses. Zeroing on the Hall sensor before every change removes that.

**Encoder (Dec 7 encoder test).** The gearbox is 30:1 and the encoder gives 7 pulses per motor turn, so one screw
turn = 210 C1 pulses. The guard moves 0.716 mm per screw turn. The firmware counts every edge of C1 and C2 with the
ESP32's hardware pulse counter (4x = 844 counts per turn, about **1178 counts per mm**, the default `CPM`). The old
firmware counted only C1 rising edges with CPM 164: that constant was wrong (the guard moved about 56% of each
change) and 1x counting drifted up to ~0.13 mm per move from noise on C1/C2. After updating, the board drops its
old saved settings once and redoes the Hall scan at the first length command.

Each length change runs in three steps:
1. In, until the Hall sensor sees the magnet.
2. Slowly out, until the reading crosses its trigger level. That point is the zero. It's exact because the Hall sensor senses the guard itself.
3. Out to the new length, counting encoder steps from the zero.

The last move is always outward, so the slack never ends up in the cut length.

½" is the shortest length: for it, the guard is pushed gently into its hard stop.

## Wiring (additions to BarBotSchematicV3)

| Hall sensor | Maker-ESP32 |
|---|---|
| VCC | 3.3V row (NOT 5 V: IO35 can't take 5 V) |
| GND | GND |
| OUT | IO35 (the schematic's HALL net) |
| A1104 switch only: 10 kΩ from OUT to 3.3V | (IO35 has no internal pull-up) |

- **Sensor type:** it works with the schematic's A1104 (switch) or an analog 49E-type sensor (no pull-up needed).
- **Mounting:** put the magnet on the moving guard and the sensor on a fixed part, so they're 1–3 mm apart when the guard is at ½".
- **Magnet orientation:** the A1104 only reacts to one magnet pole. If the first scan says "no magnet seen", flip the magnet.

Everything else is as before:

| Part | Maker-ESP32 |
|---|---|
| Motor | Motor1 terminal (IO13/IO27) |
| Encoder | IO26 / IO25 |
| Force pads (seen from the front) | IO36 bottom left of center, IO34 bottom right of center, IO39 top center (this firmware reads only 36 and 39) |
| BNO055 SDA / SCL | IO21 / IO22 |
| BNO055 Vin / GND | 3.3V / GND |
| BNO055 RST | IO33 |
| BNO055 ADR, PS0, PS1 | GND (I2C, address 0x28) |
| BNO055 INT | IO14 (wired in V4, not used by the firmware) |

## Firmware

- **PlatformIO (VS Code):** open this folder, Upload, then Monitor at 115200.
- **Arduino IDE:** make a folder `hairbarbot_guard_hall`, copy `src/main.cpp` into it as `hairbarbot_guard_hall.ino`, select ESP32 Dev Module, and install the library "Adafruit BNO055".

**At power-up,** the guard must be at ½" and the cutter held on your forehead. The firmware records:
- the Hall reading at home (the "what it reads at zero" reference)
- the IMU orientation, as the forehead pose

**The first length command scans the Hall sensor once,** taking about 5 s. The guard goes into the hard stop, then out about 20 mm while it records the reading. The result is saved in flash.

| Command | What it does |
|---|---|
| `25.4` or `L 25.4` | guard length in mm (zero, then move out) |
| `LI 1 1/4` | length in inches |
| `HOME` | go to ½" |
| `ZERO` | zero only |
| `STOP` | stop now (works mid-move) |
| `REF` | record the forehead orientation now |
| `STATUS` | full status |
| `HALL` | Hall reading now |
| `HALLCAL` | scan the Hall sensor again |
| `TRIGLEN <mm>` | trigger length measured with calipers |
| `CPM <n>` | encoder counts (4x) per mm of guard travel, about 1178 |
| `STREAM 1` | turn on the data lines |
| `M100 S60 P500` | raw motor test |

The status line stays the team's `ST qw qx qy qz fsrA fsrB guard target state flags`, so `pc/app.py` can still read it. Hall and zeroing details go on a separate `GS` line.

## Location only, no movement: `where_test.py`

```
python where_test.py        # needs hairbarbot_serial.py in the same folder
```

This script only reads the IMU. It never sends a length, home or zero command, so the guard stays still,
and USB power alone is enough (no 12 V).

| Command | What it does |
|---|---|
| `setup` | hold on the top of your head, then on your forehead |
| `ref` | forehead again |
| `where` / `where log` | live position (log also saves a CSV) |
| `test [n]` | accuracy test at 6 spots, n rounds |
| `plot` | live top and side view |

## Python script

```
pip install pyserial
python hairbarbot_serial.py              # finds the Maker-ESP32 (CH340) by itself, or --port COM5
python hairbarbot_serial.py haircut      # go straight to the haircut
```

Opening the port restarts the board, so have the guard at ½" and the cutter on your forehead when you start it.

**`setup`** (once per mounting) asks for two poses:
1. Hold the cutter on the top of your head. This finds which IMU axis points into the scalp, and is saved in `hairbarbot_imu.json`.
2. Hold it on your forehead. This sets yaw 0.

**`cal`** (once) uses calipers:
1. The guard stops at the zero point. Measure it and the script sends `TRIGLEN`.
2. The guard goes to 1½". Measure it and the script works out and sends `CPM`.

**`haircut`** asks for the side, top, back and front lengths. As you move the cutter around the head, it prints:
- the region (top, front, left side, right side, back), with yaw and pitch (yaw 0 = face, +90 = client's left; pitch 0 = crown)
- the guard length
- `CHANGING LENGTH …` when the region changes

It waits for both force pads to be released (cutter lifted) before changing. While changing it shows "LIFT THE CUTTER" if the pads are pressed, because zeroing runs the guard in to ½".

**`seq`** runs a list of lengths, e.g. `1/2in, 1in, 3/4in`, with a pause at each (seconds, or wait for Enter).

**Checking how accurate the location is:**
- **`where`:** live region, yaw/pitch and position in cm on an average head (front/back, left/right, above/below ear level).
  `where log` also saves every reading to `where_<time>.csv`.
- **`test`:** hold the cutter at 6 known spots (crown, above each ear, back, nape, forehead) and press Enter at each.
  It reports the error at each spot in degrees and cm, the left/right symmetry and, with `test 3`, the repeatability.
  Results go to `accuracy_<time>.csv`.
- **`plot`:** a live top + side view of the head with the cutter's dot and trail (`pip install matplotlib`).
- **`--head female` / `--head male`:** switch the head size used for the cm numbers (default: average).

**`where`** without `log` shows the live location only. **`ref`** re-records the forehead (head moved, or the IMU heading drifted).

Location assumptions (IMU only, no AprilTags yet):
- the head stays still and upright
- the cutter sits flat on the scalp

The BNO055's heading drifts slowly (IMUPLUS has no compass), so run `ref` again every few minutes.

## Tested in a simulation (not on hardware yet)

The firmware was compiled on a PC against a simulated guard:
- 8.3 mm of slack, a hard stop at ½", a 2.5% scale error, and an analog or A1104 Hall sensor
- an IMU mounted at an odd angle on a head turned 35° in the room

The Python script drove it over pipes.

Results:
- **Zero repeatability:** ±0.005 mm.
- **After `cal`:** 1", ¾" and 1¾" landed within 0.01 mm of the real target.
- **Head location:** it detected top → left → back → right → top within about 3°, and changed length at each region.
- **STOP:** stops within 0.1 s.
