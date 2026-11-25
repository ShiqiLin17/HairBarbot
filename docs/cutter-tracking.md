# Cutter tracking: design decisions

*Decided November 2026. This replaces the "How it knows where it is on the head" section of the
[main README](../README.md) (orientation-only tracking with rollers). Code that still follows the old
approach is listed under [What this makes obsolete](#what-this-makes-obsolete).*

## Why we changed the approach

- **The cutter is stamped, not rolled.** The Flowbee vacuum cutter works best when it comes straight
  down onto the head, then lifts off and comes down again somewhere else. It doesn't work when rolled
  across the head, so the **final design has no rollers**.
- **The cutter can land at any tilt.** The old design assumed the device always points along the
  surface normal, so its orientation gave the spot on the head. A tilted landing gives a very
  different (wrong) spot, so orientation alone isn't enough. We need the cutter's **position** too.
- **The old design didn't know if the cutter was on the head.** In the air, the controller still
  worked out a "spot" from orientation and could let the clipper run with the guard set for the
  wrong spot. The vacuum pulls hair in before the guard touches, so that can cut hair too short.

## How cutting length is set (unchanged)

An **adjustable-length guard** sets the distance from the blade to the scalp. The motor makes the
guard longer or shorter to change the length of hair that's left.

## The three parts of the new design

### 1. Position: markers on the cutter, seen by the phone's front camera

- **Detector:** OpenCV's ArUco detector (in the main OpenCV package, `objdetect`, since OpenCV 4.7).
- **Tag family:** **AprilTag 36h11**, read with the ArUco detector (`DICT_APRILTAG_36h11`).
- **Why this combination:** the detector and the tag family are separate choices.
  - ArUco's detector is fast (simple thresholding and outline tracing).
  - Any two 36h11 codes differ by at least 11 of their 36 bits. Hair is full of fine stripes that
    look like dark squares to a detector; a random pattern almost never matches a 36h11 code.
  - Small ArUco dictionaries (e.g. 4×4, 16 bits) were **rejected**: their codes are only a few bits
    apart, so hair texture can be read as a tag. Also keep the detector's error correction low
    (OpenCV's default accepts codes with several wrong bits).
- **Layout: several tags on different sides of the cutter**, not one dodecahedron. If a hand or the
  head blocks some tags, others are still likely to be visible.
  - All tags are fixed to the cutter, so they act as **one rigid body**: each tag's position and
    angle on the cutter comes from CAD, and one pose is solved from all tags in view together.
  - The tags need to sit where CAD says they are. The Flowbee housing isn't our CAD, so mount tags
    on our printed parts (or in printed pockets), and check their positions once with a calibration
    photo.
- **Same camera as head tracking.** ARKit face tracking already gives us the front-camera picture
  every frame, so the head and the cutter are measured by the same camera and we get the cutter's
  pose relative to the head directly.

### 2. Orientation: the IMU (BNO055) on the cutter

- Fused with the camera pose: the camera gives good position, the IMU gives smooth orientation.
- When only one tag is visible at a steep angle, it can fit two mirrored poses. The IMU picks the
  one whose orientation matches.
- The IMU bridges short moments when no tag is visible.

### 3. Contact: force sensors on the guard

- The clipper is only allowed while the guard is pressed against the head.
- Sensor type is still open (below).

## Open questions

### Force sensor type

| Option | Pros | Cons |
|---|---|---|
| FSR (e.g. Interlink 402) | Cheap, thin, one resistor + one analog pin | Poor accuracy (tens of %), reading creeps under steady load. Fine for touching / not touching |
| Thin-film piezoresistive (e.g. FlexiForce A201) | More linear and repeatable than an FSR, same wiring | Still creeps; the small sensing area must sit exactly in the load path |
| Generic thin film (e.g. RP-C series) | Very cheap | About FSR quality, large unit-to-unit variation |
| Strain-gauge load cell + HX711 | Accurate, repeatable, real force | Bulkier; HX711 reads only 10 or 80 times per second (delay) |
| Microswitches | Simple, robust | On/off only, needs a little travel |
| Capacitive (skin) | No moving parts | Hair and sweat make it unreliable |

Note: "thin-film pressure sensor" and FSR are mostly the same kind of part. Where the sensors sit
matters more than which one we buy. Current leaning: the guard rests on **3 sensors between the
guard and the cutter body** (not on the surface that touches the head). Three readings also show
whether the guard landed flush. Because the guard moves, the sensors either ride with it (wiring to
a moving part) or sit at a fixed point the guard presses on.

### Other open questions

- **Force threshold:** how hard do people press when stamping onto hair? Not measured yet; needed
  before choosing a sensor.
- **Back of the head:** the front camera can't see the cutter behind the head. Options: a second
  camera behind the user, the user turning their head (ARKit face tracking stops at about 60°), or
  IMU plus a flush-landing check for those areas only.
- **Guard length while in the air:** proposal: set the guard to the longest length the style needs
  near the estimated landing spot, so on contact it can only get shorter (the clipper stays off
  until it reaches the right length). The guard moves at most 15 mm/s (`GUARD_VMAX`), so big changes
  take a second or two.
- **Tag size and placement:** estimate about 25–30 mm tags at 40–50 cm from the phone. Untested.
- **Detection on real hair and during a fast stamp (motion blur):** test in the BarBot app.

## What this makes obsolete

- Rollers and the roller encoder (AS5600) and the "rolling" logic in `pc/controller.py`.
- Finding the spot from orientation alone and the 4-spot calibration (`pc/orientation.py`).
- The clipper permit check in `pc/controller.py` must add **contact** and use the marker-based spot.
- The main README and `docs/build-book.html` still describe the roller design.
