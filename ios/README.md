# iPhone apps: BarBot (developer test app) and HairBarbot (user app)

One Xcode project, `ios/BarBot/BarBot.xcodeproj`, builds two apps:

- **HairBarbot** (`ios/BarBot/HairBarbot/`): the **user-facing app**. See
  [HairBarbot: the user app](#hairbarbot-the-user-app) below.
- **BarBot** (`ios/BarBot/BarBot/`): the **developer test app**, described first.

Code both apps use is in `ios/BarBot/Shared/`.

## BarBot: developer test app

**BarBot is our developer testing app.** Everything in `ios/BarBot/` was built to try
out and measure the pieces HairBarbot needs on an iPhone: 3D head scanning, fitting a
head model, and live head tracking. It shows the engineering on purpose: raw numbers,
colored error dots, debug toggles, test recorders and log files.

**It is not the app users will see.** What we learn here goes into the separate
**user-facing app, HairBarbot**, which hides this machinery behind a simple flow (scan
once, then cut). HairBarbot reuses the parts that worked (the StandardCyborg fork and
`Shared/`) rather than this app's screens.

## What's in the test app

| Tab | What it's for |
|---|---|
| **Scan** | Scan a head with the front 3D camera (StandardCyborg), save scans as PLY files with gravity, name and label them (front/left/right/back), merge scans, and **Fit Head Model**: fit the FLAME head model to a scan, test it against another scan, and **Save → Use for Tracking**. Saved heads are listed at the bottom. |
| **Track** | Live head tracking with Apple's face tracking (ARKit). **Line Up** the saved head with your face once; then the whole head is drawn on the camera picture. Buttons: **Mask** (Apple's face mask), **Head** (drawn head + opacity), **Depth** (live depth check: measured points colored blue / green / red by distance from the head, per-region errors), **Fix** (depth-corrected pose), **Smooth** (One Euro filter). **Record** runs 10-second tests and logs the results. |
| **Depth Check** | The first test: the distance from the front 3D camera to the center of the picture, checked against a tape measure. |
| **Cutter** | Bluetooth link to the Rev 3 cutter board (`Shared/CutterLink.swift`). Scan and connect to `HairBarbot-XXXX`; live readings (guard length, encoder, motor power, force sensors, IMU angles and calibration); a short **motor test**; IMU setup; a STOP button; link check (status lines per second, longest gap, STOP → FAULT time) and a raw console. Same commands as over USB. |
| **Guard** | Guard length control (the team's guard controller, in the firmware). Live length in mm and inches with a gauge, the controller's step, Hall reading, counts per mm, slack. **1/2" … 1-3/4"** buttons or any mm value (**L**), **HOME** (hard stop), **ZERO** (Hall mode), STOP, manual homing as a fallback. Setup: counts per mm, slack (**BACKLASH**), Hall mode, **HALLCAL**, **TRIGLEN**. Tests with calipers: **displacement test** (MOVE steps; error per move, play between nut and guard, scale, with buttons to apply the suggested slack and counts per mm) and **length sequence** (L steps; error and spread per length). Saved to `TrackLogs/guard-*.csv`. |
| **Cutter Track** | Live cutter tracking from the cutter's AprilTags (tag36h11, IDs 0 left, 1 right, 2 back) seen by the front camera, together with the lined-up head from Track. Draws only the head, the cutter (simplified from the CAD) and a small phone, **no camera picture**: drag to orbit, pinch to zoom, **Phone / Side / Top** views. Readout: tags seen, detection ms and rate, corner error, "tags agree" (two tags in view), **guard-to-scalp distance**, force sensors if the cutter is connected. With the cutter connected, the 3D guard slides out to the **guard length the cutter reports** (its contact points, the guard-to-scalp distance and the uncertainty sphere move with it). **IMU fusion** (button **IMU**): with the cutter connected and **Settings → Calibrate IMU** done once (hold still in 8 orientations, then twist for 5 s), the cutter's BNO055 samples (Bluetooth, ~100/s) are fused with the tag poses in the `CutterFusion` package. Tags seen: **TAGS+IMU** (blue), smoother, especially in angle. Tags lost: **IMU** (orange), the IMU carries the cutter on, which fades as the uncertainty (blue sphere at the guard) grows and is hidden past ±25 mm or 3 s. A 3 s trail shows the guard's path colored by source. Without fusion (off, not calibrated, no IMU) it's tags only: held, faded after 0.5 s, hidden after 3 s. **Record 10 s** tests (steadiness, touch, two tags, dropout) go to `TrackLogs/cutter-log-v2.csv` + `TrackLogs/cutter-imu-v2.csv` + `TrackLogs/cutter-contact.csv` (replayable on a Mac, see `ios/CutterFusion/`). **Force pads** (three FSRs on the guard face: TOUCH1 bottom left, TOUCH2 top, TOUCH3 bottom right; sent on every IM line): a pressed pad tells the fusion that point of the guard is on the head model (one distance per pad, so three pads also give the tilt); HUD dots ●○● and orange dots in the 3D view show which pads are pressed, plus each pad's distance *before* the pull (the honest touch-test number). Settings: tag size, each tag's turn in its pocket, detection size, force threshold, use contact, IMU fusion. |

Files the app writes (all visible in the Files app under **On My iPhone → BarBot**):
`Scans/*.ply`, `Heads/*.json` (saved heads: FLAME shape numbers + line-up),
`Heads/*.obj` (exported meshes), `TrackLogs/track-log.csv` (test runs), `TrackLogs/cutter-log-v2.csv` + `TrackLogs/cutter-imu-v2.csv` + `TrackLogs/cutter-contact.csv` (Cutter Track test runs; the older `cutter-imu.csv` has no force pads, `cutter-log.csv` no IMU columns), `TrackLogs/imu-mount.json` (the IMU calibration, for replays).

## How head tracking works (current best version)

1. **Scan** the head with a swim cap on, then **fit** the FLAME head model to the scan.
   This gives the full head, including the back the camera can't see during a haircut.
2. **Line up** once: Apple's face mask is snapped onto the fitted head's face.
3. **Every frame (60/s):** Apple's face pose + the line-up places the head.
4. **Every depth picture (15/s), the "Fix":** the measured depth points on the face,
   nose and ears are snapped onto the head model. The small move this takes corrects
   Apple's pose.
5. **Smooth** with a One Euro filter: smooths heavily when still, lightly when moving.

## What we've learned so far

These findings should shape the user-facing app:

- **Apple's face pose alone is not accurate enough for cutting.** Compared with the
  measured depth, Apple's face sat 8–21 mm off and up to ~6° turned, and the error
  changes as the head turns. Correcting it with the depth camera (Fix) brought the
  regions it doesn't use for the correction (forehead, scalp) to within a few mm at
  every angle we tried.
- **Scan with a cap.** With hair, the fitted head followed the hair (forehead ~1 cm
  too far out). With a swim cap the forehead lined up to about 0.3 mm on average and
  the scalp to about 5 mm rms.
- **The depth camera's noise floor is about ±2 mm** at 40–50 cm. Single readings
  flicker at that level; averages over time are much better.
- **Tracking needs the face in view.** Beyond about 60° of head turn Apple's tracking
  stops. The phone has to stay in front of the person.
- **Scan slowly.** Turning too fast makes the scanner lose tracking.
- Remove earbuds and similar for tests; they show up as errors on the ears.

Next: run the recorded tests (steadiness, expressions, known turns), then check the
whole chain against real cutter touch points once the cutter's position relative to
the phone is known.

## HairBarbot: the user app

A guided app with no engineering numbers on screen. Its look follows
[`design/`](../design/README.md): colors only from `Color.brand` (the generated
`design/ios/BrandColors.swift`, which the target uses in place), red only for safety.

| Screen | What the user sees |
|---|---|
| **Home** | Cutter card (**Connect** to a cutter over Bluetooth; **Change** → **Rename** / Disconnect), **Start Haircut**, **Scan a New Head**, and **People** (saved heads; tap for a 3D view, **Rescan**, **Delete**). |
| **Scan** | Get ready (swim cap, no glasses/earbuds, light, phone on a stand) → how scanning works (go slowly; play each sound: tick = good, low beep = slow down, chime = done) → **Scan 1: turn right** until the sounds stop → check it → **Scan 2: turn left** → check the merge of 1 + 2 → **Scan 3: hold the phone and raise it over the head** → check the merge of all three → the head model is fitted → **save under the person's name**. Each check screen has **Redo** for the latest scan only. A spoken 5-second countdown, spoken prompts, and a chime when a scan ends, since the person can't see the screen while turning. |
| **Haircut** | Choose the person → **choose a style** on their own scanned head (Fade, Soft fade, Classic short, Short all over, Even 2 / 2.5 cm), colored by cut length; **Adjust lengths** sets top / front / sides / back / neck and the fade → **Ready** checklist: cutter connected, cutter set up (guard zero measured, motion sensor set up once), guard homed (asks you to lift the cutter first), face lined up → **Start Haircut** → **cutting screen** (below) → **summary** (what's cut, time, **Touch Up** or **Back to Home**). **Practice without the cutter** runs the same screen and logic with a pretend cutter and guard. |

### Running a haircut (phone ↔ cutter over Bluetooth)

The phone runs the haircut itself; no PC is needed. Every camera frame (`HaircutSession`):

1. **Where is the cutter on the head?** `CutterTracker` follows the head (Apple's face pose × the
   person's line-up × the depth Fix) and the cutter (AprilTags + the cutter's IMU over Bluetooth in
   `CutterFusionFilter`, with the three force pads as contact updates), the same tracking as BarBot's
   Cutter Track tab. `HeadSpotLocator` turns that into a spot (yaw, pitch) two ways: from the guard's
   position while the tags are seen, and from the cutter's into-scalp direction while it's pressed flat
   (2+ pads) — which keeps working at the back of the head, where the tags are hidden. If the two
   disagree by more than 15°, the app asks to see the cutter.
2. **Which length?** Shiqi's style map (`GuardMap`, a port of `pc/styles.py`), taking the **longest**
   length anywhere under the cutter (its ~4 cm footprint plus the location's uncertainty), so hair is
   never cut shorter than the style; whenever the app isn't sure, the style's longest length.
3. **Tell the guard** with `G <mm>` (`GuardCommander`): rounded up to 0.5 mm, worked out from the
   target the board reports (it ignores changes under 0.5 mm), at most 10 a second, within the
   cutter's real range (its shortest length is the measured zero + 0.5 mm, about 1.6 cm, read from the
   `GS` line; shorter parts of a style are cut at that length, and the Ready screen says so).
4. **Can I cut here?** (`CutGate`): Stopped, Paused, Face the phone, Show the cutter, Finding the
   cutter, Not here (face/ears/neck), **Lift the cutter** (guard shorter than needed), Wait for the
   guard, Place the cutter, **Cut here**. The Rev 3 board has no clipper relay, so this is coaching,
   not a switch: STOP stops the guard, the clipper's own switch stops the blade.
5. **Coverage** (`CoverageGrid`): a spot counts as cut after 0.4 s under the cutter while the gate
   says Cut here. At 97% the app suggests Finish.

The guard moves while the cutter is on the head (homed once at the start, no re-zero between lengths).
While the guard motor runs the pads read motor shake, so the fusion ignores them, but the haircut
keeps the last "pressed" state (the cutter didn't leave the head because the guard moved).

**The cutting screen** is for one person cutting their own hair, phone on its stand in front of them:
a status banner at the top (words + icon + status color: the one answer that matters at a glance),
the head **as in a mirror** (move the cutter right, the ring moves right), turning slowly to show the
side being cut (Reduce Motion: five fixed views), colored by the style with **cut areas striped** and
the cutter as a ring that grows with the uncertainty; "Guard 1.8 cm → Style here 1.8 cm" in large
type; progress and the next area; Pause, Finish, and STOP. Sounds mean what they meant in the scan
(soft tick = a new patch cut, low beep = wait / lift, chime = an area done) and a voice says the
things that need a different action (Lift the cutter, Face the phone, the area, area done). The
speaker button turns sounds and voice off. Leaving the app pauses the haircut.

**Naming your cutter:** the first time a cutter connects, the app offers to name it ("Bryson's
BarBot"). The name is saved on the cutter (`NAME <text>` in the firmware: phones see it when they
scan) and on the phone (iOS shows a cached name for a while). The list shows the board's fixed id
(`HairBarbot-XXXX`) under a custom name.

The logic is in the `HaircutControl` package (`ios/CutterFusion/`), tested on a Mac with
`swift test`: the Swift styles match `pc/styles.py` at every spot (`tools/style_golden.py` writes the
reference values; re-run it if the Python styles change), and simulated haircuts of every style check
that hair is never cut shorter than the style and that the whole head gets covered.

The PC controller (`pc/app.py`) still runs haircuts for the team's tests, but the user app no longer
uses it.

Saved data: the fitted head as `Heads/<name>.json` (same format as BarBot's saved heads)
and the merged scan as `Scans/<name>-merged.ply`. Scans in progress are kept in
`CurrentScan/` until Save. All visible in the Files app under **On My iPhone → HairBarbot**
(on for now, for testing).

## Code map

| Where | What |
|---|---|
| `ios/BarBot/HairBarbot/` | The user app (SwiftUI). `HomeView`, `ScanFlow` (the scan steps) + `ScanFlowView`, `GuidedScanView`, `HaircutFlowView` (person, style, lengths), `CuttingScreens` (Ready checklist, cutting screen, summary, STOP), `SetupScreens` (line up, cutter motion-sensor setup), `HaircutSession` (the haircut loop + real and practice cutter sources), `CutterTracker` (head + cutter tracking), `CutterCard` (Bluetooth cutter, naming), `HaircutHeadView` (head colored by cut length; mirrored cutting view), `BrandStyles` |
| `ios/BarBot/BarBot/` | The test app (SwiftUI). `ScanView`, `HeadFitView`, `MergeView`, `TrackView`, `DepthCheck`, `OneEuroFilter`, `TrackRecorder`, … |
| `ios/BarBot/BarBot/Guard/` | The Guard tab: `GuardView` (controls, gauge, setup) and `GuardTests` (displacement test and length sequence, ported from the team's guard scripts) |
| `ios/BarBot/BarBot/CutterTrack/` | The Cutter Track tab (its geometry, tag tracker and force pads are in `Shared/Tracking/`): `CutterTrackSession` (face tracking + head + cutter each frame, tags + IMU into the fusion filter), `CutterScene` (3D view), `CutterTrackView`, `cutter.obj` + `cutter_guard.obj` (made by `tools/cutter_model/`; the guard is separate so it can slide) |
| `ios/BarBot/Shared/Tracking/CutterIMUCalibration.swift` | The guided Calibrate IMU steps (rest poses → mount, twist → delay) |
| `ios/CutterFusion/` (`HaircutControl`) | The haircut loop's logic, pure Swift (HairBarbot): `Styles` (styles and `GuardMap`, port of `pc/styles.py`), `HeadGeometry` (spots, head surface), `HeadSpotLocator`, `CutPlanner` + `GuardCommander`, `CutGate`, `CoverageGrid`. Tests: parity with the Python styles, simulated haircuts |
| `ios/BarBot/Shared/Tracking/` | Tracking parts both apps use: `CutterGeometry`, `CutterTagTracker`, `ForceContact`, `CutterIMUCalibration`, `OneEuroFilter`, `DepthCheck` (the Fix), `HeadDistance` |
| `ios/CutterFusion/` | IMU + tag fusion as a local Swift package (BarBot and HairBarbot): `CutterFusionFilter` (error-state Kalman filter, rewinds for late inputs), `Frames` (the real ↔ ARKit-mirrored conversion), `BoardClock`, `MountCalibration`. `swift test` runs synthetic tests on a Mac; `swift run FusionReplay <cutter-log-v2.csv> <cutter-imu-v2.csv> <imu-mount.json> [--contacts cutter-contact.csv]` replays a phone recording with tag dropouts cut in, to measure and tune |
| `ios/Vendor/AprilTag/` | AprilTag 3 C library (tag36h11) + `cutter_pose.c` (multi-tag cutter pose), as a local Swift package; synthetic-picture tests in `Tests/` |
| `ios/BarBot/Shared/` | Used by both apps: `CutterLink` (Bluetooth link to the cutter), `ScanStore`, `HeadStore` (saved heads), `ScanSounds`, `Merger`, `HeadFitting` (model loading, fitting, head mesh view), `LineUp` |
| `ios/BarBot/Shared/HeadModel/` | `FLAMEHead.bin` (committed) and `FLAMEMasks.bin` (not committed: [download it from the team Drive](https://drive.google.com/file/d/1Wr-eSjot-3BVAxbzyxc-B23IfUYjKwft/view?usp=sharing) or generate it, see `tools/flame/README.md`) |
| `ios/Vendor/StandardCyborgCocoa/` | Our fork of StandardCyborg (git submodule, [brysonmedd/StandardCyborgCocoa](https://github.com/brysonmedd/StandardCyborgCocoa)): scanning, gravity in scans, scan merging (`SCPointCloudMerging`), head model fitting, face line-up, surface check and depth snap (`SCHeadModelFitting`). **The reusable core for the user-facing app.** |
| `tools/flame/` | Converts the FLAME download into the app's model files |
| `docs/ios-test-log.md` | Results of hands-on tests |

## Building

Open `ios/BarBot/BarBot.xcodeproj` in Xcode, pick the **HairBarbot** or **BarBot**
scheme and your iPhone, and press ⌘R. Before
the first build, run `git submodule update --init` and get `FLAMEMasks.bin`: download it from the
[team Drive](https://drive.google.com/file/d/1Wr-eSjot-3BVAxbzyxc-B23IfUYjKwft/view?usp=sharing) into `ios/BarBot/Shared/HeadModel/`, or generate it (see `tools/flame/README.md`). Needs an iPhone with a front 3D (TrueDepth) camera.
With a free Apple developer account, installed builds stop working after 7 days.
