# HairBarbot — smart haircutter (BU robotics class, Lab 3)

**The cutter is a Flowbee** (vacuum clipper) with a motorized **outer guard**. The guard slides on printed rails
and sets how long the hair is left: about **1/2" to 1-3/4"** by design, **about 13–25 mm for now** (the bench-tested limit). The user **picks the cutter up and
places it** on the head, one spot at a time (it doesn't roll over the head).

In the **app** the user picks a hairstyle, for example **"Fade 2 cm → 4 cm"**. HairBarbot works out which spot
the cutter is on and moves the guard to the length that spot needs. The clipper only runs when the cutter is
sitting flat on the head, in the right place, with the guard at the right length.

> Design history: a big "halo" robot → handheld with a headband → handheld with rollers that rolled over the head →
> **now: pick up and place, with force sensors and AprilTags (36h11)** (Nov 2026). Older versions are in the git history.
> The guard drive options (D2.2 screw, C3/C4 scissor) are compared in
> [docs/guard-drive-options.pdf](docs/guard-drive-options.pdf) (Carlos).

## The device in 3D

<a href="https://raw.githack.com/ShiqiLin17/HairBarbot/main/docs/3d/index.html"><img src="docs/images/assembly-preview.gif" width="420" alt="The final D2.2 HairBarbot assembly putting itself together, then turning"></a>

**[Open the interactive 3D viewer →](https://raw.githack.com/ShiqiLin17/HairBarbot/main/docs/3d/index.html)**
It plays the assembly, then you can orbit, zoom and pan from any angle; click a part to select, isolate or hide it,
explode the model, cut a section through it, and slide the guard through its length range.
All 23 parts come from the final D2.2 Onshape assembly ([cad/d22_final/](cad/d22_final/README.md)).

For a quick look without leaving GitHub, open
[HairBarbot_D22_assembly_view.stl](cad/d22_final/HairBarbot_D22_assembly_view.stl): GitHub shows it in its own 3D viewer.

## Pitch deck (ME416 Shark Tank)

<a href="https://www.canva.com/d/yxydD2hArgF6Wbo"><img src="docs/pitch/pitch-preview.gif" alt="HairBarbot pitch deck, slides cycling" width="640"></a>

**[Open the deck in Canva →](https://www.canva.com/d/yxydD2hArgF6Wbo)** · 19 slides: problem, market, our research and test data, the prototype,
business model and the ask.

<details>
<summary><b>All slides</b> (click to expand)</summary>

<table>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-01.png"><img src="docs/pitch/slide-01.png" alt="Slide 1: Title"></a><br><sub>1. Title</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-02.png"><img src="docs/pitch/slide-02.png" alt="Slide 2: The problem"></a><br><sub>2. The problem</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-03.png"><img src="docs/pitch/slide-03.png" alt="Slide 3: Market"></a><br><sub>3. Market</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-04.png"><img src="docs/pitch/slide-04.png" alt="Slide 4: Our solution"></a><br><sub>4. Our solution</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-05.png"><img src="docs/pitch/slide-05.png" alt="Slide 5: The prototype"></a><br><sub>5. The prototype</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-06.png"><img src="docs/pitch/slide-06.png" alt="Slide 6: How it works"></a><br><sub>6. How it works</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-07.png"><img src="docs/pitch/slide-07.png" alt="Slide 7: Research: head sizes"></a><br><sub>7. Research: head sizes</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-08.png"><img src="docs/pitch/slide-08.png" alt="Slide 8: Test: iPhone 3D camera"></a><br><sub>8. Test: iPhone 3D camera</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-09.png"><img src="docs/pitch/slide-09.png" alt="Slide 9: Test: scanning + tracking"></a><br><sub>9. Test: scanning + tracking</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-10.png"><img src="docs/pitch/slide-10.png" alt="Slide 10: Test: locating the cutter"></a><br><sub>10. Test: locating the cutter</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-11.png"><img src="docs/pitch/slide-11.png" alt="Slide 11: Design decision: guard drive"></a><br><sub>11. Design decision: guard drive</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-12.png"><img src="docs/pitch/slide-12.png" alt="Slide 12: Target customers (survey)"></a><br><sub>12. Target customers (survey)</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-13.png"><img src="docs/pitch/slide-13.png" alt="Slide 13: Competition"></a><br><sub>13. Competition</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-14.png"><img src="docs/pitch/slide-14.png" alt="Slide 14: Business model"></a><br><sub>14. Business model</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-15.png"><img src="docs/pitch/slide-15.png" alt="Slide 15: Where we are today"></a><br><sub>15. Where we are today</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-16.png"><img src="docs/pitch/slide-16.png" alt="Slide 16: Go-to-market"></a><br><sub>16. Go-to-market</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-17.png"><img src="docs/pitch/slide-17.png" alt="Slide 17: The team"></a><br><sub>17. The team</sub></td><td align="center" width="33%"><a href="docs/pitch/slide-18.png"><img src="docs/pitch/slide-18.png" alt="Slide 18: The ask"></a><br><sub>18. The ask</sub></td></tr>
<tr><td align="center" width="33%"><a href="docs/pitch/slide-19.png"><img src="docs/pitch/slide-19.png" alt="Slide 19: Thank you"></a><br><sub>19. Thank you</sub></td></tr>
</table>

Previews are exported from Canva and can lag behind the live deck.
</details>

> **iPhone apps (in progress):** head scanning and head tracking are being rebuilt for the iPhone in
> [`ios/`](ios/README.md). **HairBarbot** is the **user-facing app**: a guided three-part head scan saved
> under the person's name, then choose a person and style to cut (styles, cutting and the Bluetooth link
> are placeholders for now). **BarBot** is our **developer test app**: it shows all the engineering (raw
> numbers, error maps, test logs) so we can measure what works. See [ios/README.md](ios/README.md).
> To build either app you need `FLAMEMasks.bin` (not in the repo): **[download it from the team Drive](https://drive.google.com/file/d/1Wr-eSjot-3BVAxbzyxc-B23IfUYjKwft/view?usp=sharing)**
> into `ios/BarBot/Shared/HeadModel/`.

**Build book (drawings, parts, wiring, safety, plan):** [view online](https://claude.ai/artifact/Dp9PoMTY2UsaEqChMMuXZ6) · source in [`docs/build-book.html`](docs/build-book.html)

## How it knows where the cutter is on the head

Full explanation: **[docs/cutter-tracking.md](docs/cutter-tracking.md)**. In short, three things work together:

1. **IMU (BNO055) on the cutter.** When the cutter sits flat on the head it points along the scalp's surface
   normal, so the direction it points picks out the spot (using the head's shape). Works everywhere, including
   the back of the head, but its heading drifts slowly and it's only right when the cutter is seated flat.
2. **Two force sensors (FSRs) in the scalp face** (top-left and bottom-right). Both pressed = the cutter is
   sitting flat on the head. One or none = it's lifted or rocked, so the clipper stays off.
3. **AprilTags (36h11) on the cutter** (left, right and rear plates). The camera that tracks the face also sees the tags,
   so it knows where the cutter touches the head in mm. Very accurate while visible; can't see the back of the head.

How they combine: **tags visible → the tags give the spot**, and each sighting corrects the IMU's drift and
calibration error. **Tags hidden → the corrected IMU gives the spot.** If the tags and the IMU disagree by more
than 20°, the clipper stays off until they agree again.

Spots are given as **yaw** (around the head: 0 = face, +90 = the client's left, 180 = back) and **pitch** (down
from the crown). The head shape (average female/male, your circumference, or a swim-cap 3D scan) turns
directions and points into spots.

## What's in the repo

```
firmware/hairbarbot_handheld/  full firmware for a haircut (Rev 8: Freenove ESP32-WROOM + TB6612): guard drive, BNO055, force pads,
                               USB + Bluetooth link to the laptop controller and the iPhone apps
firmware/guard_test_maker_esp32/  the team's bench test that got the guard mechanism working (old Maker-ESP32 pins)
firmware/fsr_test/             streams the 3 force-pad voltages; RESULTS.md = chosen resistor (33k) + touch thresholds
pc/app.py                      controller + API (python app.py --sim  /  --port /dev/cu.usbmodem...)
pc/controller.py               50 Hz loop: seated? -> where -> length -> clipper allowed? -> coverage map
pc/cutter_tracking.py          combines the IMU with AprilTag sightings (and corrects the IMU's drift)
pc/orientation.py              quaternion math, calibration (Kabsch), no-cut zones (face, ears), head-shape lookups
pc/styles.py                   hairstyles: length per region + fade (e.g. "Fade 2 cm -> 4 cm")
pc/serial_link.py              serial protocol to the ESP32 + a full simulator (fake board + fake user placing the cutter)
pc/fsr_test_gui.py             live plot + log of the force-pad voltages, used to pick the resistor (--demo for fake data)
pc/vision/cutter_tags.py       find the cutter's AprilTags (36h11) in a picture; print the tags
pc/vision/head_scalp.py        webcam: find the face, estimate head pose, draw where the scalp is
pc/vision/head_profile.py      head sizes (ANSUR II averages, your measurement, or a 3D scan) + startup menu
pc/vision/face_mesh.py         MediaPipe 478-point face mesh (tracks turned heads)
pc/vision/head_viewer.py       3D wireframe head viewer window
pc/vision/head_scan.py         import a phone 3D scan (taken with a cap on) as a head profile
pc/camera_head.py              camera tracking for the controller: head pose + cutter tags in the same picture
pc/tests/                      tests: simulated haircut, cutter tracking, head tracking, face/scalp, head sizes, scans
pc/live/                       Node.js + Socket.io live app: client app + operator dashboard
ios/                           iPhone apps: HairBarbot (user app) + BarBot (developer test app) + StandardCyborg fork; see ios/README.md
tools/flame/                   converts the FLAME head model for the iPhone app
docs/cutter-tracking.md        how the cutter is located (IMU + force pads + tags), iPhone hand-off, open questions
docs/guard-drive-options.pdf   Carlos's comparison of the guard drives (D2.2 screw, C3 and C4 scissors)
docs/ios-test-log.md           results of hands-on iPhone app tests
docs/budget.xlsx               parts list + budget (pick-and-place design)
docs/build-book.html           build book: drawings, parts, wiring, safety, 5-week plan (open in a browser)
design/schematic/              KiCad schematics of the cutter electronics (V2, V3, V4 = current)
design/                        user-app brand: style guide, color tokens (Swift + CSS), app icon; see design/README.md
AGENTS.md                      pointers for AI agents (UI work -> design/)
```

## 1. Try it now (no hardware)

```bash
git clone https://github.com/ShiqiLin17/HairBarbot.git
cd HairBarbot/pc
pip install flask numpy pyserial opencv-python
cd live
npm install
npm run demo          # starts the simulated controller + the live app
```
- **http://localhost:3000** — client app: choose a hairstyle (3D preview), then watch the head fill in as the
  simulated user places the cutter spot by spot. Shows the area, the guard length vs what that spot needs, whether
  the cutter is on the head, and what's left.
- **http://localhost:3000/operator** — team dashboard: Home guard → Start calibration → Record each spot →
  Finish calibration (or "Skip calibration (sim)"). Then start a haircut from the client app.
  Watch **Located by** switch between *camera tags* (front and sides) and *IMU* (back of the head), and the
  force-pad chart. Try **Lift cutter**, **Hide / show tags** and **Turn head 30°** mid-cut.
- Tests: `cd pc && python -m pytest tests` (about 2 minutes; one test runs a whole simulated haircut).
  The simulated IMU drifts like a real one, so the tests check that the tags correct it.

### No IMU yet: bench mode
Run `python3 app.py --port PORT --bench` (and `npm start` in `pc/live`). In the operator dashboard,
**Skip calibration (bench)**, start a haircut in the client app, then click a spot (Top, Nape, Face…): the real
guard moves to that spot's length while both force pads are pressed (or turn on **Pretend pads pressed**).
The PC app shows when cutting would be allowed (the board has no clipper relay or LED output yet).

## 1b. Face, head and scalp (webcam + 3D)

```bash
cd pc
python3 -m pip install opencv-python numpy mediapipe
python3 vision/head_scalp.py --mirror
```
- **Face tracking:** MediaPipe Face Landmarker finds 478 points on the face and keeps tracking with the head
  turned about 60–70° either way. The face mesh is drawn on the video (key `m` toggles it). If MediaPipe isn't
  installed it falls back to OpenCV's YuNet, which needs both eyes visible. The face model (~3.6 MB) downloads
  automatically the first time.
- **Head pose + scalp:** five mesh points (eyes, nose, mouth corners) give the head's yaw / pitch / roll and
  distance. A head model is attached behind the face; the visible scalp above the face/ear no-cut line is drawn,
  colored by the chosen style (`--style fade25`). If the face is lost for a moment, the last pose stays on screen.
- **3D view:** press `v` for a separate window with a rotatable wireframe head and the live face mesh on it
  (drag to turn, scroll to zoom). Or on its own: `python3 vision/head_viewer.py --sex female`.
- Keys: `q` quit, `s` screenshot, `m` mesh, `v` 3D view.

**What the camera can and can't do:** it measures the *face* surface. It can't see bone or the back of the head,
so the skull shape is an **estimate** from the head-size menu, unless you use a 3D scan (below).

**Head size menu** (at startup): `1` female, `2` male, `3` personalized, `4` saved 3D scan (if you have one).
Options 1 and 2 use median head sizes from **ANSUR II**, the 2012 U.S. Army anthropometric survey of 1,986 women
and 4,082 men ([data](https://www.openlab.psu.edu/datasets/ansur2/), Gordon et al., NATICK/TR-15/007):

| | head circumference | head length | head width | ear to top of head |
|---|---|---|---|---|
| Female | 56.0 cm | 19.0 cm | 14.7 cm | 12.7 cm |
| Male | 57.4 cm | 20.0 cm | 15.4 cm | 13.1 cm |

Option 3 asks for head circumference with units (`57 cm`, `22.5 in`, `570 mm`) and scales the average head.
Skip the menu with `--sex female`, `--sex male`, `--head-circ "57 cm"` or `--scan vision/profiles/<name>.json`.

### Most accurate: a 3D head scan with a cap on

(The iPhone app in `ios/` does this better now: a guided TrueDepth scan with a FLAME head model fitted to it.)

Hair sits 1–5 cm above the scalp, so scanning hair gives the wrong shape. A thin **matte wig cap or swim cap**
flattens it to a few mm and scans far better than shiny or wet hair.

1. Put on the cap. Sit still, face relaxed, looking straight ahead.
2. Scan with a phone app (Polycam, Scaniverse, …): walk slowly around the head about 30 cm away, covering the
   top and back. Export as **OBJ, PLY or STL**.
3. `python3 vision/head_scan.py my_scan.obj --name shiqi` → a 3D window opens. Check the orange hairline is at
   the forehead and the face is at the front (`f` flips front/back, `[` `]` turn 5°), then `s` to save.
4. The profile is saved to `pc/vision/profiles/shiqi.json` and shows up as option 4 in the menu.
5. Take the cap off before cutting. The scan can be reused for later haircuts.

The import subtracts 3 mm for the cap and flattened hair (`--cap`) and assumes the scan is upright with Y up,
as phone AR scans are (`--up z` otherwise).

## 2. Electronics (Freenove ESP32-WROOM + TB6612FNG in the sensor box on the cutter)

**Rev 8 wiring (Dec 10 2026):** a **Freenove ESP32-WROOM** board in the **Freenove breakout
board**, and a **TB6612FNG** motor driver breakout ("BarBot Cutter Electronics" Rev 8). It's the same ESP32 chip as
the earlier Maker-ESP32, so the signal pins are the same as Rev 4. Use the breakout's **inner** silkscreen labels, the ones next to the module (ESP32); the outer labels are ESP32-S3 numbers (outer "21" is a GND pin on the ESP32, outer "41" is IO21).
The BNO055, Hall sensor and force pads are unchanged.
The board has **no E-stop, trigger, clipper relay, vacuum relay or rolled-distance encoder** yet.

| Freenove pin | Connects to |
|-----------|-------------|
| IO13 / IO27 | TB6612 AIN1 / AIN2. AO1 / AO2 → N20 guard motor M1 / M2 (100 nF across the motor). STBY and PWMA tied to 3.3 V; channel B unused |
| IO26 / IO25 | N20 encoder C1 / C2 (encoder powered from 3.3 V) |
| IO35 | Hall sensor OUT, 10 kΩ pull-up to 3.3 V. A1104 VCC on **5V0** (100 nF to GND). Magnet on the moving guard, sensor on a fixed part, 1–3 mm apart at the shortest length |
| IO36 (VP) / IO39 (VN) / IO34 | force pads TOUCH1 bottom left / TOUCH2 top / TOUCH3 bottom right, seen from the front (FSR to 3.3 V, **33 kΩ** to GND, 100 nF to GND). Thresholds: [`firmware/fsr_test/RESULTS.md`](firmware/fsr_test/RESULTS.md) |
| IO14 / IO33 | BNO055 SDA / SCL (I2C address 0x28: ADR, PS0, PS1 to GND; Vin 3.3 V). Moved off IO21/IO22 so all wiring is on the breakout's left side. SDA was planned on IO32, but IO32 is held to GND on the current board |
| — | BNO055 RST and INT: leave **unwired**. A RST wire picked up motor noise and reset the IMU (Dec 8); the board pulls RST high itself and the firmware resets it over I2C. Add 4.7 kΩ pull-ups from SDA and SCL to 3V3 |
| Power | **One 12 V adapter** (~12.6 V) into a screw-terminal barrel adapter with two leads: one to the breakout's DC jack (makes 5V0 and 3V3, 0.5 A max), one to TB6612 VM (100 µF 25 V at VM). Motor current never flows through the ESP32 board. **USB is for uploading only: unplug the 12 V while USB is in.** The firmware scales motor power by 6/12.6 (the guard moves as it did on the 6 V test setup) and caps it at 12 V on the motor |

Never connect IO6–IO11 (flash) or IO16/IO17 (PSRAM). IO0/2/12/15 are boot pins: keep them empty. The breakout's pin
LEDs flickering on unused pins is normal.

The guard firmware zeroes on the Hall sensor before every length change, counts the encoder in hardware (about
1178 counts per mm of guard travel) and always finishes moving outward, so the nut's slack never ends up in the cut
length. In Carlos's test, 7 moves in a row ended within about 2.3 mm. Commands and tools:
[`firmware/hairbarbot_guard/README.md`](firmware/hairbarbot_guard/README.md). CAD and print files:
[`cad/d22_final/`](cad/d22_final/README.md).

### Firmware

`firmware/hairbarbot_handheld` is the firmware for this board: the phone apps and the PC app (`pc/app.py`) talk to
it. It runs the guard the same way as Carlos's tested guard firmware ([`firmware/hairbarbot_guard/`](firmware/hairbarbot_guard/README.md)),
sets the **guard length** (1/2" to 1-3/4", 12.7–44.45 mm), streams the BNO055 IMU (IMUPLUS mode, no magnetometer)
and the force pads, and takes the same commands over USB and Bluetooth. The full command list is at the top of
the firmware file.

**Homing (Hall mode, the default):** the guard homes **once after power-up, when the user agrees** (the board prints
`EVT NEED_HOME` and never moves on its own). HOME runs in until the Hall sensor sees the magnet, then out until it lets
go: that's the zero. It never touches the hard stop and is refused while a force pad is pressed (lift the cutter).
Lengths then go straight there on the encoder count, with **no re-zero between lengths**. If the Hall ever sees the
magnet where the encoder says it can't be, the board stops, clears "homed" and prints `EVT REHOME`: lift the cutter
and HOME again. Once per build: HOME, measure the guard with calipers, send `TRIGLEN <mm>`. Until then the board
refuses `G` lengths from the PC app. Carlos's version in `firmware/hairbarbot_handheld_carlos/` re-zeroes before
every length change instead; the main firmware doesn't, on purpose (the PC sends new lengths while cutting).

Libraries for the Rev 3 firmware (Arduino Library Manager): **NimBLE-Arduino** (2.x), **ESP32Encoder**. The BNO055
is driven through its registers, so it needs no library. The older stepper firmware and `firmware/bench_test` use
**AccelStepper** and **Adafruit BNO055**.
Board: **ESP32 Dev Module** (install "esp32 by Espressif" in Boards Manager). From the terminal with `arduino-cli`:
```bash
cd firmware/hairbarbot_handheld
arduino-cli compile --fqbn esp32:esp32:esp32 .
arduino-cli upload  --fqbn esp32:esp32:esp32:UploadSpeed=115200 -p /dev/cu.usbserial-XXXX .   # fast upload fails on our board
```

**Bluetooth:** the firmware also advertises as `HairBarbot-XXXX` (printed on USB at startup) and takes the
same commands over Bluetooth (Nordic UART Service), so the iPhone can connect. USB keeps working at the same
time. Test it with the **Cutter** tab in the BarBot app, or with a free app like nRF Connect.

- **Not in the schematic yet: trigger, E-stop and clipper relay.** Until they're added, the board can't switch the
  Flowbee: the user runs it and cuts only while the app says it's OK. Add them **before any test on a person**.
- **Mains:** switch the clipper with an enclosed low-voltage outlet relay (e.g. IoT Power Relay) on a GFCI strip.
  Never hand-wire 120 V. Have RASTIC check it before first power-up.
- **IMU mounting:** any orientation works for the iPhone app (BarBot's **Calibrate IMU** measures it). For the PC app,
  mount the BNO055 so its Z axis points from the cutter toward the scalp, or change `CLIP_AXIS` in `pc/config.py`.
- **AprilTags (36h11):** `python3 pc/vision/cutter_tags.py --print tags.png`, print at 100%, check the 50 mm bar, glue
  them on the tag plates. Then measure where each tag sits on the cutter (from the CAD) into `TAGS` in
  `pc/config.py` (the numbers there now are placeholders).

## 3. Bring-up order (one thing at a time)
1. Flash `firmware/guard_test_maker_esp32` and follow its commands (`HELP`): `M119` for the switch, encoder and
   force sensors, `M100 S60 P500` to check the motor direction, `G28` to home, `G1 X20` to move.
   Use `M92` to find counts per mm (measure with calipers), and note `PWM_MIN` and `HOME_MM`.
2. Put the force-pad readings (in the air / resting on a head) into `FSR_ON` / `FSR_OFF` in `pc/config.py`.
   The guard numbers (1178 counts per mm, directions) are already in `firmware/hairbarbot_handheld`.
3. Tags: `python3 pc/vision/cutter_tags.py --camera 0` should draw the cutter's axes on the tags.
4. Flash `firmware/hairbarbot_handheld`, then run the controller and `npm start` in `pc/live`:
   ```
   python3 app.py --port /dev/cu.usbserial-XXXX --camera 0 --head female   # or male, "57 cm", vision/profiles/<you>.json
   ```
   `--camera 0` turns on head tracking and the tag sightings (webcam on the table, facing the user).
   The firmware prints `ERR IMU not found on I2C` at start-up if the BNO055's wiring is off.

## 4. Calibrate on each user
In the operator dashboard: **Start calibration** → for each spot (top, back, left, right), place the cutter flat
on the head (both pads pressed), keep still, **Record** → **Finish calibration**. It reports how well the spots
agree (±degrees). This gives the IMU a starting point; after that, every time the camera sees the tags it fixes
the IMU's error, so a rough calibration is fine.
- Keep your face toward the camera while recording. After calibration you can turn your head while cutting.

## 5. Safety layers (keep all of them)
| Layer | Where | What it does |
|-------|-------|--------------|
| E-stop contact A | hardware (**not wired yet**) | cuts clipper power directly |
| Trigger pole 2 | hardware (**not wired yet**) | clipper can't run unless the user holds the trigger, even if the code freezes |
| E-stop contact B | firmware (**not wired yet**) | fault: clipper off, guard stops |
| Force pads | firmware + PC | clipper off unless BOTH pads are pressed (the cutter is on the head) |
| Permit lease | firmware | the laptop must re-allow the clipper every 20 ms; if it stops, the clipper is off within 150 ms |
| Guard jam | firmware | motor driven but the encoder doesn't move → fault (screw drive) |
| **Wrong spot** | PC, 50 Hz | clipper off while the guard isn't within ±1 mm of the length this spot needs |
| Tags vs IMU | PC | clipper off if the camera's tags and the IMU disagree about where the cutter is by > 20° |
| No-cut zones | PC | clipper off near the face and ears (trim those by hand) |
| Lost sensor | PC | clipper off if the IMU stops working |
| Unexpected clipper | PC | if the board reports the clipper on without permission → full stop |

Testing: mannequin heads and balloons until RASTIC signs off. First human tests: team members, longest length.

## 6. Things you'll tune
- `pc/config.py` — `FSR_ON` / `FSR_OFF`, the tag positions `TAGS` and size `TAG_SIZE_MM`, `GUARD_TOL`,
  `MARKER_GAIN` (how fast tags correct the IMU), `LOC_DISAGREE_DEG`, coverage settings.
- `pc/styles.py` — add hairstyles from the barber interviews (each = 5 lengths + optional fade, about 13–25 mm for now).
- `pc/orientation.py` — the no-cut zone table (`ZONE_YAW` / `ZONE_PITCH`).
- Firmware — everything marked MEASURE once the motor/servo arrives.

AI disclosure: initial code and design generated with Claude (Anthropic) and reviewed and modified by the team.
