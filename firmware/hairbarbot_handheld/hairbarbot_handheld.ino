/*
  HairBarbot handheld - firmware for the Rev 8 cutter board (Freenove ESP32-WROOM + TB6612FNG)
  =============================================================================================
  The GUARD slides out of the cutter on an M4 lead screw driven by an N20 DC motor with an encoder.
  How far it sticks out sets how long the hair is left: 1/2" (12.7 mm, against the hard stop) up to
  1-3/4" (44.45 mm).

  This board (schematic: "BarBot Cutter Electronics" Rev 8, Dec 10 2026): a Freenove ESP32-WROOM board
  in the Freenove breakout board. It's the same chip as the old Maker-ESP32, so the signal
  pins are the Rev 4 ones; the motor driver is now a separate TB6612FNG breakout. It:
    - drives the guard motor through the TB6612FNG (channel A; STBY and PWMA tied to 3.3 V, so the two
      AIN pins carry direction AND speed) and moves the guard to a length using its encoder
    - reads a BNO055 orientation sensor over I2C (SDA IO14, SCL IO33, address 0x28; RST and INT left unwired) in IMUPLUS
      mode (gyro + accelerometer, no magnetometer: the motor is too close). Its samples go to the
      phone 100 times a second ("IM" lines), where they're fused with the AprilTag poses.
      The sensor is read by its own task, so the motor loop never waits on I2C.
    - reads three force sensors (FSR1..3): sent raw, and used to refuse HOME while the cutter is on the head
    - talks over USB serial AND Bluetooth (same commands on both)

  GUARD CONTROL (ported from the team's guard firmware, HairBarbot_guard main.cpp, Dec 7 2026)
    The encoder counts MOTOR turns. Slack between the nut and the guard makes the real guard lag the
    screw whenever the screw reverses. So every length change ENDS WITH AN OUTWARD MOVE:
        longer than now  -> straight out to the new length
        shorter than now -> in to 1 mm short of it, then out to it
        not homed yet    -> ERR: send HOME first
    HOME ONCE, THEN TRUST THE ENCODER (Hall mode, HALLMODE 1, the default; decided Dec 9 2026):
      HOME (asked by the user after power-up: the board never homes on its own, it prints EVT NEED_HOME)
        1. in until the Hall sensor (A1104 on IO35, read as a switch) sees the magnet
        2. out until it lets go = the ZERO (the nut is pushing outward). Never touches the hard stop.
      Lengths do NOT re-zero: they go straight there from the encoder count, and never go in to where
      the Hall should switch on (inner floor = the zero + 0.2 mm; shortest length = the zero + 0.5 mm).
      HOME and ZERO run the guard in to its shortest, so they're refused while a force pad is pressed
      (the cutter must be lifted off the head, pads released for 150 ms).
      OUT OF STEP: if the Hall sees the magnet while the encoder says the guard is outside the zero,
      the encoder can't be trusted: motor off, "homed" cleared, EVT REHOME. The user lifts the cutter and
      HOMEs again. Seen more than 5 mm outside the zero = FAULT HALL_STUCK (sensor or wiring, IO35).
      HOME faults: NO_MAGNET (the Hall never switched going in), HALL_STUCK (still on after 6 mm out).
      EVT ZERO_SHIFT: the zero moved more than 1.5 mm since the last one (a warning).
      TRIGLEN: the guard length at the zero. Once per build: HOME, measure the guard with calipers, send
      TRIGLEN <mm>. Until it's measured, G (lengths from the PC app) is refused; L still works.
      Carlos's version (firmware/hairbarbot_handheld_carlos) re-zeroes before every length change and
      holds G until the cutter is lifted; this one deliberately doesn't (the PC streams G while cutting).
    No-Hall mode (HALLMODE 0): lengths never go nearer the hard stop than 13.2 mm (SOFT_MIN_MM): driving a
    stalled motor into the stop jams the screw. HOME uses the old Hall home once HHZERO is saved (HALL HOME
    below), else the hard stop. Only HOME STOP (or HOME before HHZERO is saved) touches it: it goes 1 mm out (so it
    always has room), creeps in at 35% until the encoder stops for 100 ms (it must have moved >= 0.2 mm,
    else FAULT HOME_NO_MOTION), calls that 12.7 mm, and backs off to 12.9 mm. Stuck = FAULT, never a harder push.
    The guard length reported is the motor position minus the slack (BACKLASH, mm, default 0) while
    the nut pushes outward, so a measured slack can be compensated without the Hall sensor.
    Encoder: N20 30:1, 7 pulses per motor turn, every edge counted (4x) = 844 counts per screw turn,
    0.716 mm per screw turn = ~1178 counts per mm (measured Dec 7 with calipers).
    At power-up the guard is assumed to be at 1/2"; "homed" stays off until HOME (or H 1) confirms it.
  HALL INNER LIMIT: whenever the Hall sees the magnet, inward drive is refused, and a move that's going
    in brakes on the loop pass the Hall switches on ("EVT HALL_LIMIT <mm>"). Lengths/MOVE/D included.
    Only HOME STOP, HALLCAL and manual homing jogs may go past it (they go to the hard stop on purpose).
  OLD HALL HOME (HOME in no-Hall mode once HHZERO is saved; HH = the same, always)
    The magnet is placed so the A1104 switches ON (output low) ~15.1 mm, before the hard stop. HH:
      0. if the Hall already sees the magnet: out until it lets go, plus 0.5 mm
      1. IN: fast (IN_PCT) while more than 1.5 mm outside the known switch point, then creep (HH_PCT),
         until the Hall switches on = the ZERO -> brake on that loop pass and STAY there
         (never touches the hard stop; the nut is loaded inward, so set BACKLASH for outward lengths)
      3. if HHZERO is saved: the guard is HHZERO mm at that edge (+ the coast) -> homed
    Safety: homed and below 13.4 mm without the Hall switching = FAULT HH_NO_MAGNET; not homed, the
    stall guard faults at the hard stop (35-40% power, like HOME). Step 0 not letting go within 6 mm = FAULT.
    Prints "HH <edge counts> <edge mm>" (mm in the position before HH).
  Rev 3-8 have no E-stop, no trigger, no clipper or vacuum relay, and no rolled-distance encoder.
  The older stepper and roller versions of this file are in the git history.

  Libraries (Arduino Library Manager): NimBLE-Arduino (2.x), ESP32Encoder. The BNO055 is driven
  directly through its registers (Wire), so no IMU library is needed.
  Board: "ESP32 Dev Module" (not "Wrover Module": its PSRAM setting printed a PSRAM error on this board,
  and the firmware doesn't use PSRAM). Upload at 115200 (921600 fails partway on this board's USB chip):
    arduino-cli compile --fqbn esp32:esp32:esp32 .
    arduino-cli upload  --fqbn esp32:esp32:esp32:UploadSpeed=115200 -p <port> .
  POWER (Rev 8): ONE 12 V adapter (about 12.6 V unloaded) into a screw-terminal barrel adapter, with two leads:
  one to the Freenove breakout's DC jack (it makes the 5V0 rail for the Hall sensor and the 3V3 rail, 0.5 A
  max) and one straight to the TB6612's VM, so motor current never flows through the ESP32 board.
  USB is for uploading only: UNPLUG THE 12 V WHILE USB IS IN. With USB alone the motor won't move.

  Commands: one per line, 115200 baud on USB, or written over Bluetooth. Not case-sensitive.
    Length
      L <mm> | <mm>   guard length, up to 44.45 mm. Shorter than the shortest (Hall mode: the zero + 0.5 mm,
                      else 13.2) goes to the shortest. Needs HOME first. Sent while busy = done next.
      LI <inches>     length in inches: 1 1/4, 1-1/4, 1.25, 3/4
      G <mm>          same as L, for programs that re-send it often: acts only when it differs from
                      the target by 0.5 mm or more (out-of-range values are clamped, no ERR).
                      Hall mode: ignored until TRIGLEN is measured (one ERR says so)
      H | HOME        Hall mode: in to the magnet, out to the zero (HOME above). Pads must be released.
                      No-Hall mode: the old Hall routine (HH) if HHZERO is saved, else the hard stop
      H S | HOME STOP the old hard-stop home, always (needed once for HHZERO AUTO)
      ZERO            Hall mode only: same as HOME, then "OK zeroed"
      HH              Hall home (see HALL HOME above)
      HHZERO <mm>     right after HH: the guard's caliper length NOW -> saved as the length at the edge
      HHZERO AUTO     right after HH from a HOME STOP'd position: save the edge length the stop gave
      HHZERO 0        forget it.  HHZERO alone: print it
      MOVE <mm>       motor test: move by this much from here (+ = longer), encoder only, no zeroing.
                      Answers "MOVED <asked> <encoder mm>". Needs homed.
      S | STOP        stop now: motor off, FAULT          R  clear the fault
    Manual homing (fallback)
      H M             start manual homing         J <mm>  jog (+ = out), max 10 mm per command
      H 1             "the guard is at 1/2" now": homed    H 0     cancel
    Setup (saved on the board)
      K <counts> | CPM <counts>   encoder counts per mm of guard travel (default 1178). Alone: print it
      BACKLASH <mm>    slack between nut and guard, 0..3 mm (default 0). Alone: print it
      HALLMODE 0|1     home on the Hall sensor (default 1). Alone: print it
      HALLCAL          no-Hall mode only (the old analog scan); not needed in Hall mode
      TRIGLEN <mm>     right after HOME: the guard's caliper length NOW. The zero is worked out from it
                       (minus the coast past the zero) and saved. TRIGLEN AUTO = back to 15.1 mm, unmeasured
    Motor and IMU
      D <pwr> <ms>     motor test: drive at pwr % (-100..100, + = out) for up to 500 ms
      I                restart the orientation sensor (reset command over I2C, takes ~1 s)
      IC               save the orientation sensor's calibration (when gyro and accel are calibrated);
                       it's loaded again at every start. IC 0 forgets it.
      IMU 1 / IMU 0    also print the IM lines on USB (off by default: USB at 115200 can't keep up with
                       them plus ST; lines that don't fit are skipped, never waited for)
    PC app (pc/app.py) commands, kept so it works with this board
      C 1 | C 0        clipper permit lease (the PC re-sends it every loop). No clipper relay (Rev 3-8), so it
                       only sets flag 128 for 150 ms. No reply (it comes too often).
      V 1 | V 0        vacuum: no vacuum relay (Rev 3-8) -> ERR
    Name (Bluetooth)
      NAME <text>      the cutter's name, shown to phones when they scan (e.g. NAME Bryson's BarBot). Saved on
                       the board. Printable ASCII, up to 20 characters; keeps its upper/lower case.
      NAME? | NAME     print it        NAME -  back to the default HairBarbot-XXXX
                       Answers "NAME <id> <name>" (id = HairBarbot-XXXX, never changes)
    Info
      STATUS | ?       everything in one block       HALL  Hall reading now
      HALLLOG 1|0      Hall test lines (off at start): HE on every switch edge, HR at 50 Hz
      P                heartbeat (does nothing)      STREAM 1/0  accepted (always streaming)
  Board -> PC/phone
    ST qw qx qy qz fsrA fsrB guard target state flags     (50 Hz; same layout as the PC app expects)
       qw..qz = orientation quaternion (BNO055, IMUPLUS: heading is relative and drifts slowly)
       fsrA fsrB = force pads FSR1 (IO36, bottom left) / FSR2 (IO39, top), raw ADC 0..4095 (higher = harder)
       guard  = guard length now, mm          target = where it's going, mm
       state  : 0 NOT_HOMED, 1 BUSY (homing, zeroing, moving, manual homing), 2 READY, 4 FAULT
       flags  : 1 homed, 8 E-stop OK, 16 guard drive OK (no FAULT), 32 IMU OK, 64 trigger held,
                128 clipper permit (C 1) active, 256 phone connected, 512 motor powered,
                1024 zeroed at the Hall trigger since the last length change,
                2048 TRIGLEN measured (G is accepted)
                Rev 3-8 have no E-stop or trigger, so 8 and 64 are always set ("not blocking", as the PC
                app expects); 2 clipper and 4 vacuum are always 0.
    GS step hall_mV zeroed trigLen cpm hallMode backlash  (10 Hz)
       step = IDLE HOMING ZERO_IN ZERO_OUT MOVING SCAN_HOME SCAN_OUT TEST BACKOFF HH_CLEAR HH_IN
              MANUAL (manual homing) FAULT
    EX counts pwm fsr1 fsr2 fsr3                         (10 Hz)
       counts = motor encoder count, pwm = motor power % now, fsr = raw 0..4095 (order: see IM)
    IM t_us qw qx qy qz ax ay az lx ly lz gx gy gz cal f1 f2 f3   (~100 Hz, one per new sensor sample;
                                                           Bluetooth, and USB only after IMU 1)
       t_us     = board time of the reading, microseconds since power-up (64-bit, never wraps)
       qw..qz   = orientation quaternion, raw: 16384 = 1.0
       ax..az   = acceleration incl. gravity, cm/s^2 (sensor axes)
       lx..lz   = linear acceleration = gravity removed by the sensor, cm/s^2
       gx..gz   = turn rate, raw: 16 = 1 deg/s
       cal      = calibration status byte: bits 7-6 system, 5-4 gyro, 3-2 accel, 1-0 mag (3 = done)
       f1 f2 f3 = force pads now, raw 0..4095, smoothed over ~10 ms. Seen from the front: f1 IO36 bottom
                  left of center, f2 IO39 top center, f3 IO34 bottom right of center
       Over Bluetooth two IM lines usually share one notification (sent at least every 15 ms).
    HE counts mm level pwm      (HALLLOG 1: the moment the Hall output switches; level 1 = no magnet)
    HR ms counts mm hall_mV level  (HALLLOG 1: 50 Hz raw trace)
    EVT CHANGING <from> <to> | EVT HOMING | EVT HOME <mm> | EVT ZEROING | EVT ZEROED <mm>
      | EVT MOVING <mm> | EVT DONE <mm> | EVT NEED_HOME (power-up) | EVT REHOME <mm> (out of step)
      | EVT ZERO_SHIFT <mm>
    MOVED <asked> <moved> | OK <text> | DONE | HOMED | ERR <text> | FAULT <reason> | HALL ...

  Bluetooth (Bluetooth Low Energy, "Nordic UART Service" layout, so phone apps like nRF Connect work):
    name    the saved NAME, else HairBarbot-XXXX (last 4 hex digits of the chip's Bluetooth address, the
            board's fixed id; both printed on USB at startup)
    service 6E400001-B5A3-F393-E0A9-E50E24DCCA9E
    RX      6E400002-...  phone -> board: the command lines above. One or more lines per write;
                          the last line may leave out the newline.
    TX      6E400003-...  board -> phone: notify, the same lines as USB, each ending in \n
                          (long lines are split across notifications; join them at \n).
    One phone at a time. No pairing yet (prototype). USB and Bluetooth both work; STOP from either wins.

  SAFETY IN THIS FILE
    1. STOP (S) turns the motor off at once, from USB or Bluetooth, also in the middle of a move
       (nothing here blocks: every move runs step by step from the 5 ms control tick).
    2. Motion guards, checked every 0.3 s while the motor is powered:
         encoder barely moves                    -> motor off, FAULT STALL (except while pushing into
                                                    the hard stop on purpose: there it means "arrived")
         encoder moves opposite to the power     -> motor off, FAULT WRONG_WAY (encoder/motor direction
                                                    mismatch: without this the controller runs away)
         one step takes longer than 20 s         -> motor off, FAULT MOVE_TIMEOUT
    3. Lengths are limited to 13.2..44.45 mm (Hall mode: the zero + 0.5 mm and up); only HOME STOP touches
       the hard stop, gently. Jogs max 10 mm.
    4. The motor never moves on its own at power-up: HOME only when the user asks (EVT NEED_HOME).
    5. HOME / ZERO (which run the guard in) are refused while a force pad is pressed.
    6. The Hall seeing the magnet where the encoder says it can't be = motor off, not homed (EVT REHOME).
*/

#include <Wire.h>
#include <Preferences.h>
#include <ESP32Encoder.h>
#include <NimBLEDevice.h>
#include <esp_mac.h>
#include <esp_timer.h>
#include <ctype.h>
#include <math.h>

// ---------------------------------------------------------------- Pins (Rev 8 schematic: Freenove ESP32-WROOM)
// IO numbers as on the Freenove breakout's INNER silkscreen row (the ESP32 one; the outer row is for the S3).
// Never connect IO6-IO11 (flash) or IO16/IO17 (PSRAM pins on WROVER modules). IO0/2/12/15 are boot straps: keep empty.
const uint8_t PIN_MOT1 = 13, PIN_MOT2 = 27;   // TB6612 AIN1 / AIN2 (STBY and PWMA tied to 3.3 V)
const uint8_t PIN_ENCA = 26, PIN_ENCB = 25;   // motor encoder C1 / C2 (encoder powered from 3.3 V)
// BNO055 I2C on IO14 / IO33 (Dec 10 2026): the team keeps wiring on the breakout's left side, so not the
// usual IO21/IO22. Any ESP32 pin can carry I2C. IO12 is avoided (boot strap: a pull-up there breaks booting);
// IO32 was planned for SDA, but on the current board it's held to GND (~3-5 kOhm, cause not found), so SDA
// moved to IO14 (it toggles briefly at boot, harmless for I2C).
const uint8_t PIN_IMU_SDA = 14, PIN_IMU_SCL = 33;   // BNO055, I2C address 0x28 (ADR, PS0, PS1 to GND)
// BNO055 RST and INT are left UNWIRED. A RST wire picked up motor noise and kept resetting the IMU during
// moves (2026-12-08); the Adafruit board pulls RST high itself, and the firmware resets the IMU with its
// RST_SYS command over I2C. INT only gives motion events, which we don't use. IO33 and IO14 stay free.
const uint8_t PIN_HALL = 35;                  // A1104 Hall switch (5V0 supply), 10k pull-up to 3.3 V (input-only ADC1 pin)
// Force pads on the guard face, seen from the front: TOUCH1 (IO36, "VP") bottom edge left of center,
// TOUCH2 (IO39, "VN") top edge center, TOUCH3 (IO34) bottom edge right of center. This order is the order
// of every force list sent (EX, IM, STATUS). All three are input-only ADC1 pins.
const uint8_t PIN_FSR[3] = {36, 39, 34};      // force sensors TOUCH1..3 (analog)

// ---------------------------------------------------------------- Tunables
const float GUARD_MIN = 12.7;          // 1/2": the hard stop
const float GUARD_MAX = 44.45;         // 1-3/4"
const float JOG_MAX_MM = 10.0;
const int   MOTOR_DIR = 1;             // flip to -1 if positive power moves the guard IN
const int   ENC_DIR = -1;              // flip if moving OUT makes the count go down. -1: measured 2026-12-03
                                       // (+ power moved it out while the raw count went down)
const float DEFAULT_COUNTS_PER_MM = 1178.0;   // 4x counts per mm of guard travel (Dec 7 calipers test)
// Motor power, % (the guard firmware's 0..255 PWM values / 2.55)
const float KP = 47.0;                 // % per mm of error (was 120 PWM/mm)
const float PWM_MIN = 35.0;            // least power that still moves the guard (was 90)
const float PWM_MAX = 100.0;
const float IN_PCT = 67.0;             // zeroing: running in toward the magnet (was 170)
const float OUT_PCT = 47.0;            // zeroing / Hall scan: slow run out across the trigger (was 120)
const float DEADBAND_MM = 0.05;        // close enough
const unsigned long SETTLE_MS = 40;    // brake this long, then check the length again
const int   MAX_CORRECTIONS = 5;
const float SOFT_MIN_MM = GUARD_MIN + 0.5;   // lengths never go nearer the hard stop than this (only HOME touches it)
const float HOME_PCT = 35.0;           // HOME creeps into the stop at this (the least power that moves the guard)
const unsigned long HOME_STOP_MS = 100;      // HOME: no encoder counts this long = at the stop
const float HOME_RUNUP_MM = 1.0;       // HOME first goes this far off the stop, so it always has room to approach
const float HOME_MIN_TRAVEL_MM = 0.2;  // ...and must move at least this much on the way in, or it faults
const float HOME_BACKOFF_MM = 0.2;     // then backs off the stop (ends at 12.9 mm) so the screw isn't left jammed
const float BACKOFF_PCT = 45.0;        // back-off power (stuck = FAULT STALL, never a harder kick)
const float HH_PCT = 40.0;             // HH: creep power both ways across the Hall edge
const float HH_FLOOR_MM = GUARD_MIN + 0.7;   // HH (homed): below this without the Hall switching = FAULT
const float HH_APPROACH_MM = 1.5;      // HH: fast to this far outside the known switch point, then creep
const float HH_CLEAR_MM = 0.5;         // HH: started on the magnet: out this far past the release
const float HH_MAX_OUT_MM = 6.0;       // HH: no release within this much outward travel = FAULT
// Hall mode (HOME = in to the magnet, out to the release; ported from Carlos's version, Dec 9 2026)
const float TRIG_DEFAULT_MM = 15.1;    // guard length at the Hall zero until TRIGLEN measures it
const float MIN_OVER_TRIG_MM = 0.5;    // shortest length = the zero + this
const float FLOOR_OVER_TRIG_MM = 0.2;  // lengths never go in nearer the zero than this (the Hall stays off)
const float ZERO_PAST_MM = 3.0;        // HOME: this far inside the zero without the Hall switching = FAULT
const float HALL_FAR_MM = 5.0;         // a magnet seen this far outside the zero = sensor fault
const float ZERO_SHIFT_WARN_MM = 1.5;  // the zero moved more than this since the last one: say so
const int   PAD_ON = 600, PAD_OFF = 400;   // force pad pressed / released, raw ADC (FSR_ON/OFF in pc/config.py)
const unsigned long LIFT_MS = 150;     // all pads released this long = the cutter is lifted
const float PRE_IN_MM = 1.0;           // no-Hall mode: a shorter length goes this far past, then out
const float SCAN_TRAVEL_MM = 20.0;     // Hall scan: motor travel (more than the slack + the magnet's range)
const float MIN_HALL_RANGE_MV = 150.0; // home vs far must differ at least this much
const unsigned long STALL_MS = 300;    // motion is checked over windows this long while powered:
const long  STALL_COUNTS = 3;          //   moved less than this = stalled (or at the hard stop);
                                       //   moved more than this the wrong way = encoder backwards
const unsigned long STEP_TIMEOUT_MS = 20000;  // one step powered this long = fault
const uint32_t PWM_FREQ = 1000;      // Hz, same as the guard firmware's analogWrite (its powers were tuned at this)
// Every motor power in this file (KP, PWM_MIN, IN_PCT, HOME_PCT, the stall checks...) was tuned with a
// 6 V supply (Dec 2026). Rev 8 runs the TB6612 straight from the 12 V adapter (about 12.6 V), so the duty
// is scaled by TUNED_V / SUPPLY_V: "100 %" still means about 6 V on the 12 V N20, and the guard moves as it
// was tested. Raising MOTOR_SCALE makes the guard faster (up to about 2x) but needs the powers re-tuned,
// and the homing creep and stall checks re-tested, first.
const float SUPPLY_V = 12.6f;          // the adapter's voltage at VM
const float TUNED_V = 6.0f;            // the supply the motor powers were tuned with
const float MOTOR_SCALE = TUNED_V / SUPPLY_V;
// Hard cap on the duty, whatever MOTOR_SCALE says: 242/255 of 12.6 V = 12 V, the N20's rating.
const uint32_t MAX_DUTY = 242;
const uint8_t PWM_BITS = 8;
const unsigned long STATUS_MS = 20, EXTRA_MS = 100, CONTROL_MS = 5;

// ---------------------------------------------------------------- Objects / state
ESP32Encoder encoder;
Preferences prefs;                     // "hairbarbot": counts per mm
Preferences guardPrefs;                // "hbguard": Hall + slack settings

enum { ST_NOT_HOMED = 0, ST_BUSY = 1, ST_READY = 2, ST_FAULT = 4 };
uint8_t state = ST_NOT_HOMED;
bool homed = false;                    // HOME / H 1 / a Hall zero confirmed where the guard is
bool zeroed = false;                   // zeroed at the Hall trigger since the last length change
bool manualHoming = false;             // H M ... H 1
bool imuToUsb = false;                 // IMU 1: IM lines on USB too
unsigned long permitUntil = 0;         // C 1 (PC app's clipper permit lease): flag 128 until this time
float countsPerMm = DEFAULT_COUNTS_PER_MM;
float offsetMm = 0;                    // motor position = counts / countsPerMm + offsetMm
float guardPos = GUARD_MIN;            // guard length (motor position minus the slack, see updateGuard)
float targetMm = GUARD_MIN;
float pendingMm = NAN;                 // a length asked for while busy: done next
float pwmNow = 0;                      // motor power %, + = out
bool braking = false;
unsigned long brakeUntil = 0;          // braking (settling) until this time
unsigned long testUntil = 0;           // motor test (D) running until this time
unsigned long lastStatusMs = 0, lastExtraMs = 0, lastControlMs = 0, lastImuMs = 0;
bool hallLog = false;                  // HALLLOG 1: HE / HR test lines
int hallLevel = -1;                    // A1104 output as a digital level (1 = high = no magnet), -1 = unknown
long hallEdgeC = 0;                    // encoder count at the last level change (caught every loop pass)
uint32_t hallEdgeSeq = 0;              // +1 per level change
float hhZero = NAN;                    // saved: guard length where the Hall switches on (moving in)
float hhIn = NAN;                      // saved: where it switches on moving in (for the fast approach)
bool hhValid = false;                  // an HH just finished and nothing has moved the guard since
bool hhWasHomed = false;
long hhInC = 0;
float hhInGuardOld = 0;                // edge length in the position HH started from
uint32_t hhSeq0 = 0;                   // hallEdgeSeq when the step began
long hhMarkC = 0;
bool hhMarkSet = false;
unsigned long lastHallRawMs = 0;
const float HALL_LOW_MV = 1000, HALL_HIGH_MV = 2300;   // Schmitt thresholds for the level
const unsigned long HALL_RAW_MS = 20;
unsigned long windowStartMs = 0;       // motion guard window (see controlMotor)
long windowCounts = 0;
int windowSign = 0;                    // sign of the motor power during this window
float qw = 1, qx = 0, qy = 0, qz = 0;
int fsr[3];                             // force pads, raw 0..4095, lightly smoothed, see Force pads below
const size_t CMD_LEN = 64;
char rxBuf[CMD_LEN];
uint8_t rxLen = 0;

// Saved guard settings (from the guard firmware)
struct GuardSettings {
  bool  hallMode = true;               // home on the Hall sensor (in to the magnet, out to the zero)
  bool  hallCal = true;                // Hall read as a switch: nothing to learn (HALLCAL only in no-Hall mode)
  float hallHome = 0, hallFar = 3300, hallTrig = 1650;   // mV (low = magnet)
  float trigLen = TRIG_DEFAULT_MM;     // guard length at the zero (Hall lets go, going out)
  bool  trigManual = false;            // trigLen measured with calipers (TRIGLEN)
  float backlashMm = 0;                // slack between nut and guard
} gcfg;

bool padsTouched = false;              // a force pad is pressed (with hysteresis, see pollPads)
unsigned long padsFreeSince = 0;
bool homingByHall = false;             // this zero is a HOME: print EVT HOME
bool trigWarned = false;               // G refused once for an unmeasured TRIGLEN (said once per boot)

// Moves run as a short list of steps, one at a time, from the 5 ms control tick.
enum Step : uint8_t { STEP_IDLE, STEP_HOMING, STEP_ZERO_IN, STEP_ZERO_OUT, STEP_MOVING, STEP_SCAN_HOME,
                      STEP_SCAN_OUT, STEP_TEST, STEP_BACKOFF, STEP_HH_CLEAR, STEP_HH_IN };
const char* STEP_NAME[] = {"IDLE", "HOMING", "ZERO_IN", "ZERO_OUT", "MOVING", "SCAN_HOME", "SCAN_OUT", "TEST", "BACKOFF",
                           "HH_CLEAR", "HH_IN"};
enum Job : uint8_t { JOB_NONE, JOB_LENGTH, JOB_ZERO, JOB_SCAN, JOB_MOVE, JOB_JOG };
struct Stage { Step step; float target; };
Stage plan[4];
uint8_t planLen = 0, planIdx = 0;
Step step = STEP_IDLE;
Job job = JOB_NONE;
float stageTarget = 0;
float jobFrom = 0, moveAsked = 0;
unsigned long stepStartMs = 0;
int corrections = 0, lastSign = 0;
bool atStop = false;                   // pushed into the hard stop during this step
unsigned long scanWaitUntil = 0;
long homeStartC = 0, homeLastC = 0;    // HOMING: counts at the step start / last change
unsigned long homeLastMoveMs = 0;
const int SCAN_MAX = 600;
float scanMv[SCAN_MAX];
long  scanC[SCAN_MAX];
int   scanN = 0;
long  scanC0 = 0, scanNextC = 0, scanStepC = 1;

// ---------------------------------------------------------------- Bluetooth state
// Bluetooth callbacks run on their own task. They never run commands themselves: lines go into
// bleQueue and loop() runs them, so all command handling stays on one task, like USB.
#define NUS_SERVICE "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define NUS_RX      "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define NUS_TX      "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"
NimBLEServer* bleServer = nullptr;
NimBLECharacteristic* bleTx = nullptr;
QueueHandle_t bleQueue;                // lines from the phone, CMD_LEN bytes each
volatile bool bleConnected = false;
volatile bool bleStopRequested = false;   // "S" from the phone: handled before anything queued
volatile uint16_t bleConnHandle = 0;
const size_t BLE_NAME_MAX = 20;            // the name goes in the scan response (29 bytes of room)
char bleID[16];                        // HairBarbot-XXXX: fixed, from the chip's Bluetooth address
char bleName[BLE_NAME_MAX + 1];            // what phones see: the saved NAME, else bleID

// ---------------------------------------------------------------- Helpers
long counts() { return ENC_DIR * (long)encoder.getCount(); }
float motorMm() { return counts() / countsPerMm + offsetMm; }
float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }
bool imuOk() { return lastImuMs != 0 && millis() - lastImuMs < 200; }

// The guard follows the motor with slack (a "play" model): pushing in, the nut carries the guard
// with it (guard = motor); pushing out, the guard trails the motor by the slack (guard = motor - slack).
// In between (just after a reversal), the nut crosses the slack and the guard doesn't move.
void updateGuard() {
  float m = motorMm();
  if (m - guardPos > gcfg.backlashMm) guardPos = m - gcfg.backlashMm;
  else if (m < guardPos) guardPos = m;
}
float lengthMm() { updateGuard(); return guardPos; }
// Say where the motor and the guard are now.
void setPosition(float motor, float guardLen) {
  offsetMm = motor - counts() / countsPerMm;
  guardPos = guardLen;
}

// "S" or "STOP" (any case, spaces around): the stop command, handled before anything queued.
bool isStopLine(const char* l) {
  while (*l == ' ') l++;
  char w[6];
  int n = 0;
  while (*l && *l != ' ' && n < 5) w[n++] = toupper((unsigned char)*l++);
  w[n] = 0;
  while (*l == ' ') l++;
  return *l == 0 && (strcmp(w, "S") == 0 || strcmp(w, "STOP") == 0);
}

// Send bytes (whole lines, each ending in \n) to the phone, split to fit the link's packet size.
void bleSendRaw(const char* data, int n) {
  if (!bleConnected || !bleTx || n <= 0) return;
  int chunk = (int)bleServer->getPeerMTU(bleConnHandle) - 3;
  if (chunk < 20) chunk = 20;
  for (int i = 0; i < n; i += chunk) {
    int len = (n - i < chunk) ? n - i : chunk;
    bleTx->notify((const uint8_t*)data + i, len);
  }
}

// Send one line to the phone (if connected).
void bleSend(const char* line) {
  char buf[160];
  int n = snprintf(buf, sizeof(buf), "%s\n", line);
  if (n > (int)sizeof(buf) - 1) { n = sizeof(buf) - 1; buf[n - 1] = '\n'; }
  bleSendRaw(buf, n);
}

// One line out, to USB and the phone.
void reply(const char* line) {
  Serial.println(line);
  bleSend(line);
}

// Formatted reply (USB + phone).
void replyf(const char* fmt, ...) {
  char buf[160];
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, sizeof(buf), fmt, ap);
  va_end(ap);
  reply(buf);
}

// ---------------------------------------------------------------- Motor
// HALL INNER LIMIT: while the Hall sees the magnet, nothing drives the guard in, except the routines
// that go to the hard stop on purpose (HOME STOP, HALLCAL's home, manual homing jogs).
bool hallLimitOn() {
  return hallLevel == 0 && step != STEP_HOMING && step != STEP_SCAN_HOME && job != JOB_JOG && !manualHoming;
}

// power in %, + = guard out (longer). 0 = off (both inputs low = coast).
void setMotor(float power) {
  power = clampf(power, -100, 100);
  if (power < 0 && hallLimitOn()) power = 0;          // Hall inner limit
  pwmNow = power;
  braking = false;
  float p = power * MOTOR_DIR * MOTOR_SCALE;       // see MOTOR_SCALE: tuned at 6 V, run from 12.6 V
  uint32_t duty = (uint32_t)(fabsf(p) / 100.0f * ((1 << PWM_BITS) - 1) + 0.5f);
  if (duty > MAX_DUTY) duty = MAX_DUTY;             // never more than 12 V on the motor
  // TB6612 with PWMA held high: IN1 = PWM, IN2 = low -> drive / coast, and the other way round.
  if (p > 0)      { ledcWrite(PIN_MOT1, duty); ledcWrite(PIN_MOT2, 0); }
  else if (p < 0) { ledcWrite(PIN_MOT1, 0);    ledcWrite(PIN_MOT2, duty); }
  else            { ledcWrite(PIN_MOT1, 0);    ledcWrite(PIN_MOT2, 0); }
}

// Both inputs high = brake (TB6612: short brake), for SETTLE_MS (the control tick waits, then lets the motor coast).
void brakeNow() {
  pwmNow = 0;
  braking = true;
  uint32_t full = (1 << PWM_BITS) - 1;
  ledcWrite(PIN_MOT1, full);
  ledcWrite(PIN_MOT2, full);
  brakeUntil = millis() + SETTLE_MS;
  if (brakeUntil == 0) brakeUntil = 1;
}

void motorOff() {
  testUntil = 0;
  brakeUntil = 0;
  homingByHall = false;
  step = STEP_IDLE;
  job = JOB_NONE;
  planLen = planIdx = 0;
  setMotor(0);
}

void fault(const char* why) {
  motorOff();
  hhValid = false;
  zeroed = false;
  manualHoming = false;
  pendingMm = NAN;
  if (state != ST_FAULT) {
    state = ST_FAULT;
    replyf("FAULT %s", why);
  }
}

bool busy() { return step != STEP_IDLE || brakeUntil != 0; }

void updateState() {
  if (state == ST_FAULT) return;
  if (busy() || manualHoming) state = ST_BUSY;
  else state = homed ? ST_READY : ST_NOT_HOMED;
}

// ---------------------------------------------------------------- Hall sensor (IO35)
float hallMv() {
  long s = 0;
  for (int i = 0; i < 8; i++) s += analogReadMilliVolts(PIN_HALL);
  return s / 8.0f;
}
// "how far toward the magnet": 0 = far, 1 = home (works whichever way the voltage goes)
float hallFrac(float mv) {
  float range = gcfg.hallHome - gcfg.hallFar;
  if (fabsf(range) < 1) return 0;
  return (mv - gcfg.hallFar) / range;
}

// One fast ADC read per loop pass (digitalRead can refuse a pin analogRead has used): tracks the
// A1104 level and the encoder count at each change (HH uses it). HALLLOG 1 also prints HE / HR.
void pollHall() {
  int mv = analogReadMilliVolts(PIN_HALL);
  int lvl = hallLevel;
  if (mv < HALL_LOW_MV) lvl = 0;
  else if (mv > HALL_HIGH_MV) lvl = 1;
  if (lvl != hallLevel) {
    bool first = hallLevel < 0;
    hallLevel = lvl;
    if (!first && lvl >= 0) {
      hallEdgeC = counts();
      hallEdgeSeq++;
      if (hallLog) replyf("HE %ld %.3f %d %.0f", hallEdgeC, lengthMm(), lvl, pwmNow);
    }
  }
  // Hall inner limit: driving in and the Hall just switched on -> brake on this loop pass, not the next tick.
  // HH_IN and MOVING finish their step after the brake (runStep); a D test ends.
  if (pwmNow < 0 && hallLimitOn()) {
    brakeNow();
    if (step == STEP_TEST) testUntil = millis();
    if (step != STEP_HH_IN && step != STEP_ZERO_IN) replyf("EVT HALL_LIMIT %.2f (stopped moving in: the Hall sees the magnet)", lengthMm());
  }
  if (!hallLog) return;
  unsigned long now = millis();
  if (now - lastHallRawMs >= HALL_RAW_MS) {
    lastHallRawMs = now;
    replyf("HR %lu %ld %.3f %d %d", now, counts(), lengthMm(), mv, hallLevel);
  }
}

// ---------------------------------------------------------------- Saved guard settings
void saveGuard() {
  guardPrefs.putBytes("cfg2", &gcfg, sizeof(gcfg));   // new key: the old "cfg" had Hall mode off
}
void loadGuard() {
  if (guardPrefs.getBytesLength("cfg2") == sizeof(gcfg)) {
    guardPrefs.getBytes("cfg2", &gcfg, sizeof(gcfg));
  } else if (guardPrefs.getBytesLength("cfg") == sizeof(gcfg)) {   // first boot of this version: keep the slack
    GuardSettings old;
    guardPrefs.getBytes("cfg", &old, sizeof(old));
    gcfg.backlashMm = old.backlashMm;
    saveGuard();
  }
  hhZero = guardPrefs.getFloat("hhZero", NAN);      // own keys: changing gcfg's size would reset it
  hhIn = guardPrefs.getFloat("hhIn", NAN);
}

// ---------------------------------------------------------------- Moves, step by step
void finishJob();
bool setLength(float t);

// The shortest length that can be set (Hall mode: a little outside the zero, so the Hall stays off).
float shortestMm() {
  return gcfg.hallMode ? fmaxf(SOFT_MIN_MM, gcfg.trigLen + MIN_OVER_TRIG_MM) : SOFT_MIN_MM;
}
// Moves never go in past this (the in-then-out approach of a shorter length included).
float innerFloorMm() {
  return gcfg.hallMode ? fmaxf(SOFT_MIN_MM, gcfg.trigLen + FLOOR_OVER_TRIG_MM) : SOFT_MIN_MM;
}

void addStage(Step s, float target) {
  if (planLen < 4) plan[planLen++] = {s, target};
}

void beginStage() {
  step = plan[planIdx].step;
  stageTarget = plan[planIdx].target;
  stepStartMs = millis();
  corrections = 0;
  lastSign = 0;
  atStop = false;
  scanWaitUntil = 0;
  homeStartC = homeLastC = counts();
  homeLastMoveMs = millis();
  hhSeq0 = hallEdgeSeq;
  hhMarkSet = false;
  switch (step) {
    case STEP_HOMING:
    case STEP_SCAN_HOME: reply("EVT HOMING"); break;
    case STEP_ZERO_IN: reply("EVT ZEROING"); break;
    case STEP_HH_IN: reply("EVT HH_IN"); break;
    case STEP_MOVING:
      if (job != JOB_JOG) replyf("EVT MOVING %.2f", stageTarget);
      break;
    default: break;
  }
}

void startPlan(Job j) {
  job = j;
  hhValid = false;
  planIdx = 0;
  if (planLen == 0) { finishJob(); return; }
  beginStage();
  updateState();
}

void finishJob() {
  Job j = job;
  homingByHall = false;
  step = STEP_IDLE;
  job = JOB_NONE;
  planLen = planIdx = 0;
  setMotor(0);
  if (state != ST_FAULT) {
    float len = lengthMm();
    if (j == JOB_LENGTH) {
      replyf("EVT DONE %.2f", len);
      reply("DONE");
    } else if (j == JOB_MOVE) {
      replyf("MOVED %.3f %.3f", moveAsked, len - jobFrom);
      replyf("EVT DONE %.2f", len);
      reply("DONE");
    } else if (j == JOB_ZERO) {
      targetMm = len;
      replyf("OK zeroed: guard at the trigger, %.2f mm. Measure it, then TRIGLEN <mm> if it differs", len);
    }
  }
  updateState();
  if (!isnan(pendingMm) && state != ST_FAULT) {
    float next = pendingMm;
    pendingMm = NAN;
    setLength(next);
  }
}

// The current step is finished: brake to settle, then the next step (or the end).
void stageDone(bool settle) {
  if (settle) brakeNow(); else setMotor(0);
  planIdx++;
  if (planIdx < planLen) beginStage();
  else if (settle) { step = STEP_IDLE; }   // finishJob runs when the brake ends (controlMotor)
  else finishJob();
}

// Reached the hard stop while pushing in on purpose.
void stopReached() {
  setMotor(0);
  atStop = true;
  switch (step) {
    case STEP_HOMING:
      setPosition(GUARD_MIN, GUARD_MIN);
      homed = true;
      zeroed = false;            // at home, but the nut is pulling: the next length change zeroes again
      if (gcfg.hallMode && gcfg.hallCal) {
        float mv = hallMv();
        if (hallFrac(mv) < 0.5f)
          replyf("ERR at the hard stop but the Hall reads %.0f mV (home was %.0f): magnet moved? Run HALLCAL",
                 mv, gcfg.hallHome);
      }
      replyf("EVT HOME %.2f", GUARD_MIN);
      stageDone(false);
      break;
    case STEP_SCAN_HOME:
      setPosition(GUARD_MIN, GUARD_MIN);
      homed = true;
      scanWaitUntil = millis() + 100;   // let the reading settle, then record "home"
      break;
    default: break;
  }
}

bool stopIsGoal() { return step == STEP_SCAN_HOME; }   // HOMING checks its own (100 ms)

// Hall scan done: work out the trigger level (the guard firmware's hallScan).
void finishScan() {
  setMotor(0);
  int n = scanN;
  if (n < 20) { reply("ERR Hall scan: too few samples"); finishJob(); return; }
  int k0 = n - max(5, n / 10);
  float far = 0;
  for (int i = k0; i < n; i++) far += scanMv[i];
  far /= (n - k0);
  float home = gcfg.hallHome;          // recorded at the hard stop (SCAN_HOME)
  float range = home - far;
  if (fabsf(range) < MIN_HALL_RANGE_MV) {
    gcfg.hallCal = false;
    saveGuard();
    replyf("ERR Hall: home %.0f mV vs far %.0f mV, no magnet seen. Check the wiring (IO35, 3.3V pull-up, 5V, GND), "
           "the magnet side facing the sensor", home, far);
    finishJob();
    return;
  }
  int iFirst = -1, iTrig = -1;
  for (int i = 0; i < n; i++) {
    float f = (scanMv[i] - far) / range;   // 1 at home .. 0 far
    if (iFirst < 0 && f < 0.95f) iFirst = i;
    if (iTrig < 0 && f < 0.5f) { iTrig = i; break; }
  }
  if (iTrig < 0 || iFirst < 0) { reply("ERR Hall: the reading never crossed half way. Nothing saved."); finishJob(); return; }
  float xAuto = (scanC[iTrig] - scanC[iFirst]) / countsPerMm;
  bool stepLike = xAuto < 0.15f;
  gcfg.hallFar = far;
  gcfg.hallTrig = far + 0.5f * range;
  gcfg.hallCal = true;
  if (!gcfg.trigManual) gcfg.trigLen = GUARD_MIN + xAuto;
  saveGuard();
  // We crossed the trigger going out: that's a zero. Re-base the position on it.
  float motorNow = gcfg.trigLen + gcfg.backlashMm + (counts() - scanC[iTrig]) / countsPerMm;
  setPosition(motorNow, motorNow - gcfg.backlashMm);
  zeroed = true;
  replyf("HALL home %.0f mV, far %.0f mV, trigger %.0f mV, trigger at %.2f mm (%s)", home, far, gcfg.hallTrig,
         gcfg.trigLen, gcfg.trigManual ? "measured" : "estimated");
  if (stepLike && !gcfg.trigManual)
    reply("NOTE the reading jumps like a switch (A1104): measure the trigger length once: ZERO, then calipers, then TRIGLEN <mm>");
  reply("OK Hall sensor learned and saved");
  targetMm = lengthMm();
  finishJob();
}

// One control tick of the current step.
void runStep() {
  unsigned long now = millis();
  switch (step) {
    case STEP_HOMING: {
      // Creep in; HOME_STOP_MS without a count = at the stop. It must have moved on the way in, so
      // "too little power to move" is never taken for "at the stop".
      long c = counts();
      if (c != homeLastC) { homeLastC = c; homeLastMoveMs = now; }
      if (now - homeLastMoveMs >= HOME_STOP_MS) {
        if (labs(c - homeStartC) >= (long)(HOME_MIN_TRAVEL_MM * countsPerMm)) stopReached();
        else fault("HOME_NO_MOTION (guard didn't move in: jammed, or HOME_PCT too low)");
        break;
      }
      bool fast = gcfg.hallMode && gcfg.hallCal && hallFrac(hallMv()) < 0.6f;   // Hall: fast until the magnet is near
      setMotor(fast ? -IN_PCT : -HOME_PCT);
      break;
    }
    case STEP_SCAN_HOME:
      if (!atStop) { setMotor(-HOME_PCT); break; }
      if ((long)(now - scanWaitUntil) < 0) break;
      gcfg.hallHome = hallMv();
      scanN = 0;
      scanC0 = counts();
      scanNextC = scanC0;
      scanStepC = max(1L, (long)lroundf(SCAN_TRAVEL_MM * countsPerMm) / (SCAN_MAX - 1));
      reply("EVT SCAN (learning the Hall sensor: the guard goes out ~20 mm of motor travel)");
      planIdx++;
      beginStage();                                  // SCAN_OUT
      break;
    case STEP_SCAN_OUT: {
      long c = counts();
      if (c >= scanNextC && scanN < SCAN_MAX) {
        scanC[scanN] = c;
        scanMv[scanN] = hallMv();
        scanN++;
        scanNextC = c + scanStepC;
      }
      if (c - scanC0 >= (long)lroundf(SCAN_TRAVEL_MM * countsPerMm)) { finishScan(); break; }
      setMotor(OUT_PCT);
      break;
    }
    case STEP_ZERO_IN:                               // in until the Hall sees the magnet
      if (hallLevel == 0 && pwmNow == 0 && homed && lengthMm() > gcfg.trigLen + HALL_FAR_MM) {
        fault("HALL_STUCK (sees a magnet while the guard is far out: check IO35 and its wiring)");
        break;
      }
      if (hallLevel == 0) { stageDone(true); break; }
      if (homed && lengthMm() < gcfg.trigLen - ZERO_PAST_MM) {
        fault("NO_MAGNET (went well past the zero and the Hall never switched: sensor or magnet moved?)");
        break;
      }
      if (homeStartC - counts() > (long)((GUARD_MAX - GUARD_MIN + 1) * countsPerMm)) {
        fault("NO_MAGNET (went in the whole travel and the Hall never switched)");
        break;
      }
      // fast only while we know we're well outside the magnet, then creep
      setMotor(homed && lengthMm() > gcfg.trigLen + HH_APPROACH_MM ? -IN_PCT : -HH_PCT);
      break;
    case STEP_ZERO_OUT:                              // out until it lets go: the ZERO (the nut is pushing outward)
      if (hallLevel == 1) {
        long edge = hallEdgeSeq != hhSeq0 ? hallEdgeC : counts();
        float was = edge / countsPerMm + offsetMm - gcfg.backlashMm;   // where we thought the guard was
        float since = (counts() - edge) / countsPerMm;
        if (homed && fabsf(was - gcfg.trigLen) > ZERO_SHIFT_WARN_MM)
          replyf("EVT ZERO_SHIFT %.2f (more than %.1f mm since the last zero: check the nut and the magnet)",
                 was - gcfg.trigLen, ZERO_SHIFT_WARN_MM);
        setPosition(gcfg.trigLen + gcfg.backlashMm + since, gcfg.trigLen + since);
        homed = true;
        zeroed = true;
        targetMm = gcfg.trigLen;
        replyf("EVT ZEROED %.2f", gcfg.trigLen);
        if (homingByHall) replyf("EVT HOME %.2f", gcfg.trigLen);
        stageDone(true);
        break;
      }
      if (counts() - homeStartC > (long)(HH_MAX_OUT_MM * countsPerMm)) {
        fault("HALL_STUCK (went out 6 mm and the Hall still sees a magnet: check IO35 and its wiring)");
        break;
      }
      setMotor(OUT_PCT);
      break;
    case STEP_MOVING: {
      float err = stageTarget - lengthMm();
      if (err < 0 && hallLimitOn()) { stageDone(true); break; }   // wants in, Hall on: end here
      if (fabsf(err) <= DEADBAND_MM) {
        if (lastSign != 0) {                         // just arrived: brake, settle, look again
          lastSign = 0;
          corrections++;
          brakeNow();
          break;
        }
        stageDone(true);
        break;
      }
      if (corrections > MAX_CORRECTIONS) { stageDone(true); break; }
      int sign = err > 0 ? 1 : -1;
      if (lastSign != 0 && sign != lastSign) {       // overshot: brake before reversing
        lastSign = 0;
        corrections++;
        brakeNow();
        break;
      }
      lastSign = sign;
      setMotor(sign * clampf(KP * fabsf(err), PWM_MIN, PWM_MAX));
      break;
    }
    case STEP_HH_CLEAR: {                            // on the magnet: out until it lets go, + HH_CLEAR_MM
      long c = counts();
      if (hallLevel == 1 && !hhMarkSet) { hhMarkSet = true; hhMarkC = c; }
      if (hhMarkSet && c - hhMarkC >= (long)(HH_CLEAR_MM * countsPerMm)) { stageDone(true); break; }
      if (c - homeStartC > (long)(HH_MAX_OUT_MM * countsPerMm)) {
        fault("HH_NO_RELEASE (went out 6 mm and the Hall still sees the magnet)");
        break;
      }
      setMotor(BACKOFF_PCT);
      break;
    }
    case STEP_HH_IN: {                               // creep in until the Hall switches on
      if (hallLevel == 0) {                          // switched on: that's the ZERO; brake and stay here
        hhInC = hallEdgeSeq != hhSeq0 ? hallEdgeC : counts();
        float inOld = hhInC / countsPerMm + offsetMm;  // pushing in: guard = motor
        replyf("HH %ld %.3f", hhInC, inOld);
        hhWasHomed = homed;
        hhInGuardOld = inOld;
        hhValid = true;
        if (!isnan(hhZero)) {
          float motorNow = hhZero + (counts() - hhInC) / countsPerMm;   // + the coast since the edge
          setPosition(motorNow, motorNow);
          homed = true;
          zeroed = true;
          hhIn = hhZero;
          replyf("EVT HOME %.2f", hhZero);
        } else if (homed) {
          hhIn = inOld;
          reply("OK HH edge measured; no HHZERO saved, so the position is kept from HOME STOP. HHZERO AUTO saves it");
        } else {
          reply("ERR HH: no HHZERO saved and not homed, so the length is unknown. HOME STOP, HH, then HHZERO AUTO");
        }
        if (!isnan(hhIn)) guardPrefs.putFloat("hhIn", hhIn);
        targetMm = lengthMm();
        stageDone(true);
        break;
      }
      if (homed && lengthMm() < HH_FLOOR_MM) {
        fault("HH_NO_MAGNET (reached 13.4 mm and the Hall never switched: magnet moved?)");
        break;
      }
      if (homeStartC - counts() > (long)((GUARD_MAX - GUARD_MIN + 1) * countsPerMm)) {
        fault("HH_NO_MAGNET (went in the whole travel and the Hall never switched)");
        break;
      }
      // fast while well outside the known switch point, then creep (the Hall is watched the whole way)
      bool fast = homed && !isnan(hhIn) && lengthMm() > hhIn + HH_APPROACH_MM;
      setMotor(fast ? -IN_PCT : -HH_PCT);
      break;
    }
    case STEP_BACKOFF:                               // after HOME: off the hard stop, then brake
      if (lengthMm() >= stageTarget) { stageDone(true); break; }
      setMotor(BACKOFF_PCT);
      break;
    case STEP_TEST:
      if ((long)(now - testUntil) >= 0) {
        testUntil = 0;
        brakeNow();                                  // brake, don't coast on (~2.5 mm otherwise)
        zeroed = false;
        step = STEP_IDLE;
        targetMm = lengthMm();
        updateState();
      }
      break;
    default: break;
  }
}

// Runs every CONTROL_MS: the current step, then the motion guards.
void controlMotor() {
  unsigned long now = millis();
  updateGuard();
  if (brakeUntil) {
    if ((long)(now - brakeUntil) >= 0) {
      brakeUntil = 0;
      setMotor(0);
      if (step == STEP_IDLE && job != JOB_NONE) finishJob();   // the last step ended with a brake
    }
  } else if (step != STEP_IDLE) {
    if (step != STEP_TEST && now - stepStartMs > STEP_TIMEOUT_MS) { fault("MOVE_TIMEOUT"); return; }
    runStep();
  }

  // motion guards: every STALL_MS of power in one direction, the encoder must have moved
  // that same way. A new window starts whenever the power changes direction or stops,
  // so the motor coasting on after a reversal doesn't count.
  long c = counts();
  int sign = pwmNow > 0 ? 1 : (pwmNow < 0 ? -1 : 0);
  if (sign != windowSign) {
    windowSign = sign;
    windowStartMs = now;
    windowCounts = c;
  } else if (sign != 0 && now - windowStartMs >= STALL_MS) {
    long moved = (c - windowCounts) * sign;      // + = the way the power pushes
    if (moved < -STALL_COUNTS) { fault("WRONG_WAY"); return; }
    if (moved < STALL_COUNTS) {
      if (sign < 0 && stopIsGoal()) { stopReached(); windowSign = 0; return; }
      fault("STALL");
      return;
    }
    windowStartMs = now;
    windowCounts = c;
  }
}

// ---------------------------------------------------------------- Length change
// HOME: off the stop a little (so it always has room), creep in until it stops, back off.
// Runs only when asked (HOME / H); lengths never touch the stop.
void planHome() {
  float from = lengthMm();
  addStage(STEP_MOVING, homed ? GUARD_MIN + HOME_RUNUP_MM : from + HOME_RUNUP_MM);
  addStage(STEP_HOMING, 0);
  addStage(STEP_BACKOFF, GUARD_MIN + HOME_BACKOFF_MM);
}

bool startHome() {
  if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return false; }
  if (manualHoming) { reply("ERR finish manual homing first (H 1 or H 0)"); return false; }
  if (busy()) { reply("ERR busy"); return false; }
  float from = lengthMm();
  planLen = 0;
  planHome();
  zeroed = false;
  targetMm = GUARD_MIN + HOME_BACKOFF_MM;
  replyf("EVT CHANGING %.2f %.2f", from, targetMm);
  startPlan(JOB_LENGTH);
  return true;
}

bool startHallHome() {
  if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return false; }
  if (manualHoming) { reply("ERR finish manual homing first (H 1 or H 0)"); return false; }
  if (busy()) { reply("ERR busy"); return false; }
  if (hallLevel < 0) { reply("ERR HH: the Hall reading is in between (check the wiring): HALL"); return false; }
  float from = lengthMm();
  planLen = 0;
  if (hallLevel == 0) addStage(STEP_HH_CLEAR, 0);
  addStage(STEP_HH_IN, 0);
  zeroed = false;
  replyf("EVT HHOME from %.2f", from);
  startPlan(JOB_LENGTH);
  return true;
}

// Force pads: is the cutter on the head? Any pad pressed = on; all released for LIFT_MS = lifted.
void pollPads() {
  bool any = fsr[0] > PAD_ON || fsr[1] > PAD_ON || fsr[2] > PAD_ON;
  bool none = fsr[0] < PAD_OFF && fsr[1] < PAD_OFF && fsr[2] < PAD_OFF;
  if (!padsTouched && any) padsTouched = true;
  else if (padsTouched && none) { padsTouched = false; padsFreeSince = millis(); }
}
bool liftedNow() { return !padsTouched && millis() - padsFreeSince >= LIFT_MS; }

// Hall-mode HOME (and ZERO): in to the magnet, back out to the release. Never touches the hard stop.
// It runs the guard in to its shortest, so the cutter must be off the head.
bool startZeroHome(Job j) {
  if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return false; }
  if (manualHoming) { reply("ERR finish manual homing first (H 1 or H 0)"); return false; }
  if (busy()) { reply("ERR busy"); return false; }
  if (hallLevel < 0) { reply("ERR the Hall reading is in between: check IO35, its 3.3V pull-up and GND"); return false; }
  if (!liftedNow()) { reply("ERR lift the cutter off the head first (homing runs the guard in to its shortest)"); return false; }
  float from = lengthMm();
  planLen = 0;
  addStage(STEP_ZERO_IN, 0);
  addStage(STEP_ZERO_OUT, 0);
  zeroed = false;
  pendingMm = NAN;
  homingByHall = j == JOB_LENGTH;
  targetMm = gcfg.trigLen;
  if (homingByHall) replyf("EVT CHANGING %.2f %.2f", from, targetMm);
  if (!gcfg.trigManual) reply("NOTE the zero length isn't measured yet: after HOME, calipers, then TRIGLEN <mm>");
  startPlan(j);
  return true;
}

// OUT OF STEP: the Hall sees the magnet while the encoder says the guard is outside the zero, during an
// ordinary move or at rest (lengths never go in that far). The count can't be trusted: stop, not homed,
// and the user re-homes (lifted). Far outside the zero, it's more likely the sensor: FAULT.
void checkHallPosition() {
  if (!gcfg.hallMode || !homed || hallLevel != 0 || state == ST_FAULT || manualHoming) return;
  if (step != STEP_IDLE && step != STEP_MOVING) return;   // homing / zeroing / scans / tests expect the magnet
  if (job == JOB_JOG || job == JOB_ZERO || job == JOB_SCAN || homingByHall) return;
  float len = lengthMm();
  if (len <= gcfg.trigLen) return;                        // inside the zero: the magnet belongs there
  if (len > gcfg.trigLen + HALL_FAR_MM) {
    fault("HALL_STUCK (sees a magnet while the guard is far out: check IO35 and its wiring)");
    return;
  }
  motorOff();
  brakeNow();
  pendingMm = NAN;
  homed = false;
  zeroed = false;
  targetMm = len;
  replyf("EVT REHOME %.2f (the Hall sees the magnet, but the guard should be %.2f mm outside it: lift the cutter "
         "and HOME)", len, len - gcfg.trigLen);
  updateState();
}

bool setLength(float t) {
  if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return false; }
  if (manualHoming) { reply("ERR finish manual homing first (H 1 or H 0)"); return false; }
  if (!homed) { reply("ERR not homed: send HOME first (or H M for manual homing)"); return false; }
  if (t < GUARD_MIN - 0.05f || t > GUARD_MAX + 0.05f) {
    replyf("ERR %.2f mm is outside %.2f to %.2f mm", t, GUARD_MIN, GUARD_MAX);
    return false;
  }
  float minLen = shortestMm();
  if (t < minLen) {
    replyf("OK %.2f mm is shorter than the shortest reachable length: going to %.2f", t, minLen);
    t = minLen;
  }
  t = clampf(t, minLen, GUARD_MAX);
  if (busy()) {
    if (step == STEP_TEST || job == JOB_SCAN || job == JOB_ZERO || homingByHall) { reply("ERR busy"); return false; }
    pendingMm = t;                                   // after the current change
    targetMm = t;
    return true;
  }
  float from = lengthMm();
  planLen = 0;
  // No re-zero: straight there on the encoder count (HOME set it). The last move is always outward.
  if (t < from - DEADBAND_MM) {                      // shorter: go in past it first (never past the inner floor)
    float in = fmaxf(t - PRE_IN_MM, innerFloorMm());
    if (in < from - DEADBAND_MM) addStage(STEP_MOVING, in);
  }
  addStage(STEP_MOVING, t + 0.8f * DEADBAND_MM);     // approach outward: aim a hair long so it stops centred
  zeroed = false;
  targetMm = t;
  replyf("EVT CHANGING %.2f %.2f", from, t);
  startPlan(JOB_LENGTH);
  return true;
}

// ---------------------------------------------------------------- Orientation sensor (BNO055, I2C)
// Everything that touches I2C runs in imuTask (its own FreeRTOS task), so a slow or stuck sensor
// can never hold up the motor loop. The task hands samples to loop() through imuQueue, and text
// messages through imuMsgQueue; loop() sends both out. loop() asks the task for things through
// imuRequest.
//
// The BNO055 updates its fused output 100 times a second but has no data-ready pin for it, so the
// task reads every 5 ms and only passes a sample on when the fused data has changed. The reading
// time is the sample's timestamp (at most ~5 ms late; the phone's clock mapping absorbs that).
const uint8_t BNO_ADDR = 0x28;
const uint8_t BNO_CHIP_ID = 0x00, BNO_PAGE_ID = 0x07, BNO_DATA = 0x08, BNO_OPR_MODE = 0x3D,
              BNO_SYS_STATUS = 0x39, BNO_SYS_ERR = 0x3A,
              BNO_PWR_MODE = 0x3E, BNO_SYS_TRIGGER = 0x3F, BNO_UNIT_SEL = 0x3B, BNO_OFFSETS = 0x55;
const uint8_t BNO_MODE_CONFIG = 0x00, BNO_MODE_IMUPLUS = 0x08;
const uint8_t BNO_DATA_LEN = 0x36 - 0x08;     // 0x08..0x35: accel, mag, gyro, euler, quat, linear,
                                              // gravity, temperature, calibration status
const uint8_t BNO_OFFSETS_LEN = 22;           // calibration offsets 0x55..0x6A
// where each part sits in the block read from BNO_DATA
const uint8_t D_ACC = 0, D_GYR = 12, D_QUA = 24, D_LIA = 32, D_GRV = 38, D_CAL = 45;
const TickType_t IMU_PERIOD = pdMS_TO_TICKS(5);
const unsigned long IMU_FAIL_RESET_MS = 300;  // reads failing this long: reset the sensor (shorter glitches,
                                              // e.g. a motor starting, just lose a few samples; a reset ~1 s)
const unsigned long IMU_STUCK_MS = 500;       // reads work but no new sample this long: reset it
const unsigned long IMU_RETRY_MS = 2000;      // not running (setup failed): try again this often
bool imuStartQuiet = false;                   // retries don't repeat the setup error

struct ImuSample {
  int64_t tUs;                                // esp_timer time of the reading
  int16_t q[4], acc[3], lia[3], gyr[3];       // raw sensor units (see the IM line above)
  uint8_t cal;
};
QueueHandle_t imuQueue;                       // ImuSample, task -> loop
QueueHandle_t imuMsgQueue;                    // char[96], task -> loop
enum { IMU_REQ_NONE = 0, IMU_REQ_RESTART = 1, IMU_REQ_SAVE_CAL = 2, IMU_REQ_FORGET_CAL = 3 };
volatile uint8_t imuRequest = IMU_REQ_NONE;   // loop -> task
Preferences imuPrefs;                         // used only by the task ("hbimu" namespace)

// From the task: a message for loop() to send (dropped if the queue is full).
void imuMsg(const char* text) {
  char m[96];
  strncpy(m, text, sizeof(m) - 1);
  m[sizeof(m) - 1] = 0;
  xQueueSend(imuMsgQueue, m, 0);
}

bool bnoWrite(uint8_t reg, uint8_t val) {
  Wire.beginTransmission(BNO_ADDR);
  Wire.write(reg);
  Wire.write(val);
  return Wire.endTransmission() == 0;
}

bool bnoWriteBlock(uint8_t reg, const uint8_t* data, uint8_t n) {
  Wire.beginTransmission(BNO_ADDR);
  Wire.write(reg);
  Wire.write(data, n);
  return Wire.endTransmission() == 0;
}

bool bnoRead(uint8_t reg, uint8_t* buf, uint8_t n) {
  Wire.beginTransmission(BNO_ADDR);
  Wire.write(reg);
  if (Wire.endTransmission(false) != 0) return false;
  if (Wire.requestFrom(BNO_ADDR, n) != n) return false;
  for (uint8_t i = 0; i < n; i++) buf[i] = Wire.read();
  return true;
}

// Mode changes need settling time (datasheet: 7 ms into a fusion mode, 19 ms into CONFIG).
bool bnoSetMode(uint8_t mode) {
  bool ok = bnoWrite(BNO_OPR_MODE, mode);
  vTaskDelay(pdMS_TO_TICKS(mode == BNO_MODE_CONFIG ? 25 : 20));
  return ok;
}

// Reset (by command over I2C; RST is unwired), then set up: IMUPLUS, external crystal, saved
// calibration. Takes ~0.7-1 s.
bool bnoStart() {
  bnoWrite(BNO_PAGE_ID, 0);
  if (bnoWrite(BNO_SYS_TRIGGER, 0x20)) vTaskDelay(pdMS_TO_TICKS(50));   // RST_SYS; not answering: just look for it
  uint8_t id = 0;
  for (int i = 0; i < 100 && id != 0xA0; i++) {      // boots in ~650 ms
    vTaskDelay(pdMS_TO_TICKS(10));
    if (!bnoRead(BNO_CHIP_ID, &id, 1)) id = 0;
  }
  if (id != 0xA0) {
    if (!imuStartQuiet) imuMsg("ERR IMU not found on I2C (0x28). Check power/SDA 14/SCL 33; retrying every 2 s");
    return false;
  }
  vTaskDelay(pdMS_TO_TICKS(50));                     // answers its ID before it's ready for setup
  bool ok = bnoWrite(BNO_PAGE_ID, 0);
  ok = ok && bnoSetMode(BNO_MODE_CONFIG);
  ok = ok && bnoWrite(BNO_PWR_MODE, 0x00);           // normal power
  ok = ok && bnoWrite(BNO_UNIT_SEL, 0x00);           // m/s^2 (x100), deg/s (x16), Windows orientation
  uint8_t off[BNO_OFFSETS_LEN];
  bool restored = imuPrefs.getBytes("cal", off, sizeof(off)) == sizeof(off);
  if (ok && restored) ok = bnoWriteBlock(BNO_OFFSETS, off, sizeof(off));
  ok = ok && bnoWrite(BNO_SYS_TRIGGER, 0x80);        // use the board's 32 kHz crystal
  vTaskDelay(pdMS_TO_TICKS(10));
  ok = ok && bnoSetMode(BNO_MODE_IMUPLUS);
  uint8_t mode = 0xFF;
  for (int tries = 0; ok && tries < 3; tries++) {    // check the mode change really happened
    if (bnoRead(BNO_OPR_MODE, &mode, 1) && (mode & 0x0F) == BNO_MODE_IMUPLUS) break;
    bnoSetMode(BNO_MODE_IMUPLUS);
  }
  if (!ok || (mode & 0x0F) != BNO_MODE_IMUPLUS) {
    char m[96];
    snprintf(m, sizeof(m), "ERR IMU found but setup failed (mode 0x%02X); retrying every 2 s", mode);
    if (!imuStartQuiet) imuMsg(m);
    return false;
  }
  imuMsg(restored ? "OK IMU started (IMUPLUS, saved calibration loaded)"
                  : "OK IMU started (IMUPLUS, no saved calibration: move it around, then send IC)");
  return true;
}

// Reads the calibration offsets (only valid in CONFIG mode) and saves them.
void bnoSaveCalibration() {
  uint8_t cal = 0;
  if (!bnoRead(BNO_DATA + D_CAL, &cal, 1)) { imuMsg("ERR IMU not answering"); return; }
  int gyr = (cal >> 4) & 3, acc = (cal >> 2) & 3;
  if (gyr < 3 || acc < 3) {
    char m[96];
    snprintf(m, sizeof(m), "ERR IMU not calibrated yet (gyro %d/3, accel %d/3): hold still, then turn "
             "it to ~6 resting poses", gyr, acc);
    imuMsg(m);
    return;
  }
  uint8_t off[BNO_OFFSETS_LEN];
  bool ok = bnoSetMode(BNO_MODE_CONFIG) && bnoRead(BNO_OFFSETS, off, sizeof(off));
  bnoSetMode(BNO_MODE_IMUPLUS);
  if (!ok) { imuMsg("ERR couldn't read the IMU calibration"); return; }
  imuPrefs.putBytes("cal", off, sizeof(off));
  imuMsg("OK IMU calibration saved");
}

int16_t le16(const uint8_t* p) { return (int16_t)(p[0] | (p[1] << 8)); }

void imuTask(void*) {
  imuPrefs.begin("hbimu", false);
  Wire.begin(PIN_IMU_SDA, PIN_IMU_SCL, 100000);   // 100 kHz (as the guard firmware): sturdier against motor noise
  Wire.setTimeOut(20);                               // ms; the BNO055 stretches the clock
  bool running = bnoStart();
  unsigned long firstFailMs = 0;               // 0 = last read worked
  unsigned long lastStartMs = millis();
  unsigned long lastNewMs = millis();
  uint8_t prev[BNO_DATA_LEN] = {0};
  TickType_t wake = xTaskGetTickCount();
  for (;;) {
    vTaskDelayUntil(&wake, IMU_PERIOD);
    uint8_t req = imuRequest;
    if (req != IMU_REQ_NONE) {
      imuRequest = IMU_REQ_NONE;
      if (req == IMU_REQ_RESTART) { running = bnoStart(); firstFailMs = 0; lastStartMs = lastNewMs = millis(); }
      else if (req == IMU_REQ_SAVE_CAL) { if (running) bnoSaveCalibration(); else imuMsg("ERR IMU not running"); }
      else if (req == IMU_REQ_FORGET_CAL) { imuPrefs.remove("cal"); imuMsg("OK IMU calibration forgotten"); }
      wake = xTaskGetTickCount();
    }
    if (!running) {                            // setup failed: keep retrying (quietly after the first)
      if (millis() - lastStartMs >= IMU_RETRY_MS) {
        imuStartQuiet = true;
        running = bnoStart();
        imuStartQuiet = false;
        firstFailMs = 0;
        lastStartMs = lastNewMs = millis();
        wake = xTaskGetTickCount();
      }
      continue;
    }

    uint8_t d[BNO_DATA_LEN];
    int64_t t = esp_timer_get_time();
    if (!bnoRead(BNO_DATA, d, BNO_DATA_LEN)) {
      if (firstFailMs == 0) firstFailMs = millis() | 1;
      if (millis() - firstFailMs >= IMU_FAIL_RESET_MS) {
        imuMsg("ERR IMU stopped answering, resetting it");
        running = bnoStart();
        firstFailMs = 0;
        lastStartMs = lastNewMs = millis();
        wake = xTaskGetTickCount();
      }
      continue;
    }
    firstFailMs = 0;
    // new fused sample? (quaternion, linear acceleration, gravity)
    if (memcmp(d + D_QUA, prev + D_QUA, D_GRV + 6 - D_QUA) == 0) {
      // Reads work but nothing changes: the chip isn't running its fusion. Say why, and reset it.
      if (millis() - lastNewMs > IMU_STUCK_MS) {
        uint8_t st[2] = {0xFF, 0xFF}, mode = 0xFF;
        bnoRead(BNO_SYS_STATUS, st, 2);
        bnoRead(BNO_OPR_MODE, &mode, 1);
        char m[96];
        snprintf(m, sizeof(m), "ERR IMU gives no new data (mode 0x%02X, status %u, error %u), resetting it", mode,
                 st[0], st[1]);
        imuMsg(m);
        running = bnoStart();
        lastStartMs = lastNewMs = millis();
        wake = xTaskGetTickCount();
      }
      continue;
    }
    memcpy(prev, d, sizeof(d));
    lastNewMs = millis();

    ImuSample s;
    s.tUs = t;
    for (int i = 0; i < 4; i++) s.q[i] = le16(d + D_QUA + 2 * i);
    for (int i = 0; i < 3; i++) {
      s.acc[i] = le16(d + D_ACC + 2 * i);
      s.lia[i] = le16(d + D_LIA + 2 * i);
      s.gyr[i] = le16(d + D_GYR + 2 * i);
    }
    s.cal = d[D_CAL];
    xQueueSend(imuQueue, &s, 0);                     // loop() behind: drop (the phone sees the gap)
  }
}

// ---------------------------------------------------------------- IMU samples out (loop task)
char imBatch[320];                    // IM lines waiting to go to the phone together
int imBatchLen = 0, imBatchCount = 0;
unsigned long imBatchStartMs = 0;
const int IM_BATCH = 2;               // lines per notification
const unsigned long IM_BATCH_MAX_MS = 15;

void flushImBatch() {
  bleSendRaw(imBatch, imBatchLen);
  imBatchLen = 0;
  imBatchCount = 0;
}

void pollImu() {
  char m[96];
  while (xQueueReceive(imuMsgQueue, m, 0) == pdTRUE) reply(m);

  ImuSample s;
  while (xQueueReceive(imuQueue, &s, 0) == pdTRUE) {
    qw = s.q[0] / 16384.0f; qx = s.q[1] / 16384.0f; qy = s.q[2] / 16384.0f; qz = s.q[3] / 16384.0f;
    lastImuMs = millis();
    char line[160];
    int n = snprintf(line, sizeof(line), "IM %lld %d %d %d %d %d %d %d %d %d %d %d %d %d %u %d %d %d\n",
                     (long long)s.tUs, s.q[0], s.q[1], s.q[2], s.q[3], s.acc[0], s.acc[1], s.acc[2],
                     s.lia[0], s.lia[1], s.lia[2], s.gyr[0], s.gyr[1], s.gyr[2], s.cal, fsr[0], fsr[1], fsr[2]);
    if (n <= 0 || n >= (int)sizeof(line)) continue;
    if (imuToUsb && Serial.availableForWrite() > n) Serial.write((const uint8_t*)line, n);   // never wait
    if (!bleConnected) continue;
    if (imBatchLen + n > (int)sizeof(imBatch)) flushImBatch();
    if (imBatchCount == 0) imBatchStartMs = millis();
    memcpy(imBatch + imBatchLen, line, n);
    imBatchLen += n;
    if (++imBatchCount >= IM_BATCH) flushImBatch();
  }
  if (imBatchCount > 0 && millis() - imBatchStartMs >= IM_BATCH_MAX_MS) flushImBatch();
}

void startImuTask() {
  imuQueue = xQueueCreate(32, sizeof(ImuSample));
  imuMsgQueue = xQueueCreate(8, 96);
  // Same core as loop() (core 1), one priority above it so the 5 ms reads stay regular. It sleeps
  // while I2C transfers run, so loop() still gets the CPU.
  xTaskCreatePinnedToCore(imuTask, "imu", 4096, nullptr, 2, nullptr, 1);
}

// ---------------------------------------------------------------- Bluetooth callbacks (Bluetooth task)
class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* server, NimBLEConnInfo& info) override {
    bleConnHandle = info.getConnHandle();
    bleConnected = true;
    // Ask for a fast link: 15 ms interval (units of 1.25 ms), no skipped events, 2 s timeout
    // (units of 10 ms). These values follow Apple's rules for iPhone accessories.
    server->updateConnParams(info.getConnHandle(), 12, 12, 0, 200);
    // Connectable advertising stops by itself on connect, so no second phone can find us.
  }
  void onDisconnect(NimBLEServer* server, NimBLEConnInfo& info, int reason) override {
    bleConnected = false;
    // advertising restarts automatically (advertiseOnDisconnect)
  }
};

class RxCallbacks : public NimBLECharacteristicCallbacks {
  // One write can hold several lines; the last one may have no newline (handy for nRF Connect).
  void onWrite(NimBLECharacteristic* c, NimBLEConnInfo& info) override {
    std::string v = c->getValue();
    char line[CMD_LEN];
    size_t len = 0;
    for (size_t i = 0; i <= v.size(); i++) {
      char ch = i < v.size() ? v[i] : '\n';
      if (ch == '\r') continue;
      if (ch != '\n') { if (len < CMD_LEN - 1) line[len++] = ch; continue; }
      if (len == 0) continue;
      line[len] = 0;
      if (isStopLine(line)) bleStopRequested = true;           // STOP skips the queue (not STATUS)
      else xQueueSend(bleQueue, line, 0);                      // full queue: drop
      len = 0;
    }
  }
};

void setupBluetooth() {
  bleQueue = xQueueCreate(16, CMD_LEN);
  uint8_t mac[6];
  esp_read_mac(mac, ESP_MAC_BT);
  snprintf(bleID, sizeof(bleID), "HairBarbot-%02X%02X", mac[4], mac[5]);
  String saved = prefs.getString("name", "");
  if (!cleanName(saved.c_str(), bleName)) strlcpy(bleName, bleID, sizeof(bleName));

  NimBLEDevice::init(bleName);
  bleServer = NimBLEDevice::createServer();
  bleServer->setCallbacks(new ServerCallbacks());
  bleServer->advertiseOnDisconnect(true);

  NimBLEService* nus = bleServer->createService(NUS_SERVICE);
  bleTx = nus->createCharacteristic(NUS_TX, NIMBLE_PROPERTY::NOTIFY);
  NimBLECharacteristic* rx = nus->createCharacteristic(NUS_RX, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  rx->setCallbacks(new RxCallbacks());

  NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
  adv->enableScanResponse(true);        // the name goes in the scan response (doesn't fit next to the service ID)
  adv->addServiceUUID(NUS_SERVICE);
  adv->setName(bleName);
  adv->start();

  char buf[64];
  snprintf(buf, sizeof(buf), "Bluetooth name: %s (id %s)", bleName, bleID);
  reply(buf);
}

// A name phones can show: printable ASCII only, spaces trimmed, at most BLE_NAME_MAX characters.
// out must hold BLE_NAME_MAX + 1. False if nothing usable is left.
bool cleanName(const char* in, char* out) {
  size_t n = 0;
  while (*in == ' ') in++;
  for (; *in && n < BLE_NAME_MAX; in++) {
    unsigned char c = (unsigned char)*in;
    if (c >= 0x20 && c < 0x7F) out[n++] = (char)c;
  }
  while (n > 0 && out[n - 1] == ' ') n--;
  out[n] = 0;
  return n > 0;
}

// Uses bleName from now on: the device name and the advertisement (restarted if it was running).
void applyBleName() {
  NimBLEDevice::setDeviceName(bleName);
  NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
  bool was = adv->isAdvertising();
  if (was) adv->stop();
  adv->setName(bleName);
  if (was) adv->start();
}

// NAME <text> | NAME? | NAME | NAME -   (text keeps its case; see the command list)
void handleName(const char* arg) {
  while (*arg == ' ') arg++;
  if (*arg == '?') arg++;
  while (*arg == ' ') arg++;
  if (strcmp(arg, "-") == 0) {
    prefs.remove("name");
    strlcpy(bleName, bleID, sizeof(bleName));
    applyBleName();
  } else if (*arg) {
    char clean[BLE_NAME_MAX + 1];
    if (!cleanName(arg, clean)) { reply("ERR name: printable letters, up to 20"); return; }
    strlcpy(bleName, clean, sizeof(bleName));
    prefs.putString("name", bleName);
    applyBleName();
  }
  replyf("NAME %s %s", bleID, bleName);
}

// ---------------------------------------------------------------- Commands (USB and Bluetooth)
// "12.5" -> 12.5 (the whole text must be the number)
bool parseNum(const char* t, float& v) {
  int n = -1;
  return t && sscanf(t, "%f %n", &v, &n) == 1 && n == (int)strlen(t);
}

// Inches: "1.25", "1 1/4", "1-1/4", "3/4" (changes t)
bool parseInches(char* t, float& in) {
  for (char* p = t; *p; p++) if (*p == '-' || *p == '"') *p = ' ';
  int len = strlen(t);
  while (len > 0 && t[len - 1] == ' ') t[--len] = 0;
  while (*t == ' ') { t++; len--; }
  if (len <= 0) return false;
  int n;
  float w, a, b;
  n = -1; if (sscanf(t, "%f %f / %f %n", &w, &a, &b, &n) == 3 && n == len && b > 0) { in = w + a / b; return true; }
  n = -1; if (sscanf(t, "%f / %f %n", &a, &b, &n) == 2 && n == len && b > 0) { in = a / b; return true; }
  n = -1; if (sscanf(t, "%f %n", &w, &n) == 1 && n == len) { in = w; return true; }
  return false;
}

void printStatus() {
  float len = lengthMm(), mv = hallMv();
  reply("---- STATUS");
  replyf("guard %.2f mm (%.3f in)  target %.2f  step %s  %s%s", len, len / 25.4f, targetMm,
         state == ST_FAULT ? "FAULT" : STEP_NAME[step], homed ? "homed" : "not homed (assumed 1/2\" at power-up)",
         zeroed ? ", zeroed" : "");
  replyf("motor %.2f mm  backlash %.2f mm  counts/mm %.1f  counts %ld", motorMm(), gcfg.backlashMm, countsPerMm, counts());
  replyf("hall mode %s  hall %.0f mV (%.0f%% toward home)  learned: %s home %.0f far %.0f trigger %.0f",
         gcfg.hallMode ? "ON" : "off", mv, 100 * hallFrac(mv), gcfg.hallCal ? "yes" : "NO", gcfg.hallHome,
         gcfg.hallFar, gcfg.hallTrig);
  replyf("zero length %.2f mm (%s)  shortest length %.2f", gcfg.trigLen,
         gcfg.trigManual ? "measured" : "NOT MEASURED: HOME, calipers, TRIGLEN; G refused", shortestMm());
  replyf("pads %s", padsTouched ? "pressed (HOME refused)" : (liftedNow() ? "released" : "just released"));
  replyf("Hall level %d  HHZERO %.3f  switch-on %.3f mm", hallLevel, hhZero, hhIn);
  replyf("IMU %s  force %d %d %d", imuOk() ? "ok" : "MISSING", analogRead(PIN_FSR[0]), analogRead(PIN_FSR[1]),
         analogRead(PIN_FSR[2]));
  reply("----");
}

bool isWord(const char* cmd, const char* a, const char* b) {
  return strcmp(cmd, a) == 0 || (b && strcmp(cmd, b) == 0);
}

void handleLine(char* line) {
  {                                                 // NAME keeps its case: handled before upper-casing
    const char* t = line;
    while (*t == ' ') t++;
    if (strncasecmp(t, "NAME", 4) == 0 && (t[4] == 0 || t[4] == ' ' || t[4] == '?')) {
      handleName(t + 4);
      return;
    }
  }
  for (char* p = line; *p; p++) *p = toupper((unsigned char)*p);
  char* cmd = line;
  while (*cmd == ' ') cmd++;
  if (!*cmd) return;
  char* rest = cmd;                                 // everything after the first word
  while (*rest && *rest != ' ') rest++;
  if (*rest) { *rest++ = 0; while (*rest == ' ') rest++; }
  int len = strlen(rest);
  while (len > 0 && rest[len - 1] == ' ') rest[--len] = 0;
  char* arg = len ? rest : nullptr;
  float v;

  // a bare number = length in mm
  if (isdigit((unsigned char)cmd[0]) || cmd[0] == '.') {
    if (!arg && parseNum(cmd, v)) setLength(v);
    else reply("ERR unknown");
    return;
  }
  if (isWord(cmd, "P", nullptr)) return;
  if (isWord(cmd, "S", "STOP")) { fault("STOP_CMD"); return; }
  if (isWord(cmd, "R", nullptr)) {
    if (state != ST_FAULT) { reply("OK"); return; }
    motorOff();
    state = ST_NOT_HOMED;
    updateState();
    targetMm = lengthMm();
    reply("OK fault cleared (the next length change starts over)");
    return;
  }
  if (isWord(cmd, "?", "STATUS")) { printStatus(); lastStatusMs = 0; return; }
  if (isWord(cmd, "L", nullptr)) {
    if (arg && parseNum(arg, v)) setLength(v); else reply("ERR L <mm>, e.g. L 25.4");
    return;
  }
  if (isWord(cmd, "LI", nullptr)) {
    if (arg && parseInches(arg, v)) setLength(v * 25.4f); else reply("ERR inches: e.g. LI 1 1/4, LI 0.75, LI 3/4");
    return;
  }
  if (isWord(cmd, "G", nullptr)) {                           // re-sent often by programs: act on real changes only
    if (state == ST_FAULT || manualHoming || !arg || !parseNum(arg, v)) return;
    if (!homed) return;                             // HOME first (only when the user asks)
    if (gcfg.hallMode && !gcfg.trigManual) {        // lengths would all be off by the unmeasured zero
      if (!trigWarned) reply("ERR G refused: the zero length isn't measured. HOME, calipers, then TRIGLEN <mm>");
      trigWarned = true;
      return;
    }
    v = clampf(v, shortestMm(), GUARD_MAX);
    if (fabsf(v - targetMm) >= 0.5f) setLength(v);
    return;
  }
  if (isWord(cmd, "H", "HOME")) {
    if (state == ST_FAULT) { reply("ERR reset first"); return; }
    if (!arg) {
      if (gcfg.hallMode) startZeroHome(JOB_LENGTH);
      else if (!isnan(hhZero)) startHallHome();
      else {
        reply("OK no HHZERO saved: homing against the hard stop (then HH + HHZERO AUTO to home with the Hall)");
        startHome();
      }
      return;
    }
    if (arg[0] == 'S') { startHome(); return; }    // H S / HOME STOP: the hard stop, always
    if (arg[0] == 'M') {                            // manual homing: jog with J, then H 1
      if (busy()) { reply("ERR busy"); return; }
      manualHoming = true;
      homed = false;
      zeroed = false;
      updateState();
      reply("OK manual homing: jog with J until the guard is at 1/2\" (the hard stop), then H 1");
    } else if (arg[0] == '1') {
      if (!manualHoming) { reply("ERR start manual homing with H M first"); return; }
      if (busy()) { reply("ERR wait for the jog to finish"); return; }
      setPosition(GUARD_MIN, GUARD_MIN);
      targetMm = GUARD_MIN;
      homed = true;
      manualHoming = false;
      updateState();
      reply("HOMED");
      reply("DONE");
    } else {                                        // H 0: cancel
      motorOff();
      manualHoming = false;
      updateState();
      reply("OK");
    }
    return;
  }
  if (isWord(cmd, "J", nullptr)) {
    if (!manualHoming) { reply("ERR jog only while manual homing (H M)"); return; }
    if (busy()) return;
    if (arg && parseNum(arg, v)) {
      float from = lengthMm();
      planLen = 0;
      addStage(STEP_MOVING, from + clampf(v, -JOG_MAX_MM, JOG_MAX_MM));
      startPlan(JOB_JOG);
    }
    return;
  }
  if (isWord(cmd, "MOVE", nullptr)) {                        // relative, encoder only, no zeroing
    if (!arg || !parseNum(arg, v)) { reply("ERR MOVE <mm>, e.g. MOVE 5 or MOVE -3"); return; }
    if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return; }
    if (busy() || manualHoming) { reply("ERR busy"); return; }
    if (!homed) { reply("ERR HOME first, so the count starts at 1/2\""); return; }
    float from = lengthMm(), target = from + v;
    if (target < innerFloorMm() || target > GUARD_MAX) {
      replyf("ERR MOVE %.2f would end at %.2f mm, outside %.2f to %.2f", v, target, innerFloorMm(), GUARD_MAX);
      return;
    }
    jobFrom = from;
    moveAsked = v;
    zeroed = false;
    targetMm = target;
    planLen = 0;
    addStage(STEP_MOVING, target);
    startPlan(JOB_MOVE);
    return;
  }
  if (isWord(cmd, "HH", nullptr)) { startHallHome(); return; }
  if (isWord(cmd, "HHZERO", nullptr)) {
    if (!arg) {
      if (isnan(hhZero)) reply("OK HHZERO not set");
      else replyf("OK HHZERO %.3f mm (guard length where the Hall switches on, moving in)", hhZero);
      return;
    }
    if (busy()) { reply("ERR busy"); return; }
    if (strcmp(arg, "0") == 0) {
      hhZero = NAN;
      guardPrefs.remove("hhZero");
      reply("OK HHZERO forgotten");
      return;
    }
    if (!hhValid) { reply("ERR HHZERO: run HH first, then this before anything moves the guard"); return; }
    if (strcmp(arg, "AUTO") == 0) {
      if (!hhWasHomed) { reply("ERR HHZERO AUTO: HOME STOP first (so the edge length is known), then HH"); return; }
      hhZero = hhInGuardOld;                        // position already in this frame: no re-base
    } else {
      if (!parseNum(arg, v) || v < GUARD_MIN || v > GUARD_MAX) { reply("ERR HHZERO <caliper mm now>"); return; }
      hhZero = v - (counts() - hhInC) / countsPerMm;    // only the inward coast since the edge
      setPosition(v, v);                            // pushing in: guard = motor
      homed = true;
      zeroed = true;
      targetMm = v;
      updateState();
    }
    guardPrefs.putFloat("hhZero", hhZero);
    replyf("OK HHZERO %.3f mm saved (guard length where the Hall switches on)", hhZero);
    return;
  }
  if (isWord(cmd, "ZERO", nullptr)) {
    if (!gcfg.hallMode) { reply("ERR ZERO needs the Hall sensor: HALLMODE 1"); return; }
    startZeroHome(JOB_ZERO);
    return;
  }
  if (isWord(cmd, "HALLCAL", nullptr)) {
    if (state == ST_FAULT) { reply("ERR fault: send R to clear it first"); return; }
    if (busy() || manualHoming) { reply("ERR busy"); return; }
    if (gcfg.hallMode) { reply("OK HALLCAL isn't needed in Hall mode: HOME, measure with calipers, then TRIGLEN <mm>"); return; }
    planLen = 0;
    addStage(STEP_SCAN_HOME, 0);
    addStage(STEP_SCAN_OUT, 0);
    startPlan(JOB_SCAN);
    return;
  }
  if (isWord(cmd, "HALL", nullptr)) {
    float mv = hallMv();
    replyf("HALL %.0f mV (%.0f%% toward home) level %d", mv, 100 * hallFrac(mv),
           mv < HALL_LOW_MV ? 0 : (mv > HALL_HIGH_MV ? 1 : -1));
    return;
  }
  if (isWord(cmd, "HALLLOG", nullptr)) {
    hallLog = arg && arg[0] == '1';
    reply(hallLog ? "OK HALLLOG on (HE edges, HR 50 Hz)" : "OK HALLLOG off");
    return;
  }
  if (isWord(cmd, "HALLMODE", nullptr)) {
    if (arg) {
      if (busy()) { reply("ERR busy"); return; }
      bool was = gcfg.hallMode;
      gcfg.hallMode = arg[0] == '1';
      if (gcfg.hallMode != was) {                    // the other mode homes differently: home again
        homed = zeroed = false;
        gcfg.hallCal = gcfg.hallMode ? true : gcfg.hallCal;
      }
      saveGuard();
    }
    replyf("OK hall mode %d%s", gcfg.hallMode ? 1 : 0, gcfg.hallMode ? "" : " (HOME uses HHZERO or the hard stop)");
    return;
  }
  if (isWord(cmd, "TRIGLEN", nullptr)) {
    if (arg && strcmp(arg, "AUTO") == 0) {
      if (busy()) { reply("ERR busy"); return; }
      gcfg.trigManual = false;
      gcfg.trigLen = TRIG_DEFAULT_MM;
      homed = zeroed = false;                        // the old position no longer fits
      saveGuard();
      replyf("OK zero length back to the unmeasured default %.2f mm: send HOME (G is refused until TRIGLEN)",
             TRIG_DEFAULT_MM);
    } else if (arg && parseNum(arg, v) && v > GUARD_MIN && v < GUARD_MAX) {
      if (busy()) { reply("ERR busy"); return; }
      if (!zeroed) { reply("ERR TRIGLEN: send HOME first, measure, then TRIGLEN <mm> before moving it"); return; }
      // v = the guard NOW. It coasted on a little past the zero, so take that off.
      float trig = v - (lengthMm() - gcfg.trigLen);
      if (trig < GUARD_MIN + 0.3f || trig > GUARD_MIN + 10) {
        replyf("ERR TRIGLEN: that puts the zero at %.2f mm, which can't be right. Measure again", trig);
        return;
      }
      gcfg.trigLen = trig;
      gcfg.trigManual = true;
      saveGuard();
      setPosition(v + gcfg.backlashMm, v);
      targetMm = v;
      replyf("OK zero length %.2f mm (saved). Shortest length is now %.2f", trig, shortestMm());
    } else if (!arg) {
      replyf("OK zero length %.2f mm (%s)", gcfg.trigLen, gcfg.trigManual ? "measured" : "NOT measured");
    } else reply("ERR TRIGLEN <mm>: right after HOME, the guard's caliper length now, e.g. TRIGLEN 15.4");
    return;
  }
  if (isWord(cmd, "BACKLASH", nullptr)) {
    if (arg) {
      if (!parseNum(arg, v) || v < 0 || v > 3) { reply("ERR BACKLASH <mm>, 0..3"); return; }
      if (busy()) { reply("ERR busy"); return; }
      float m = motorMm();
      gcfg.backlashMm = v;
      saveGuard();
      guardPos = m - v;                              // as if the nut were pushing out now
      if (guardPos < GUARD_MIN && homed) guardPos = m;
    }
    replyf("OK backlash %.2f mm", gcfg.backlashMm);
    return;
  }
  if (isWord(cmd, "K", "CPM")) {
    if (arg) {
      if (!parseNum(arg, v) || v < 1) { reply("ERR counts per mm must be at least 1"); return; }
      if (busy()) { reply("ERR busy"); return; }
      float m = motorMm();
      countsPerMm = v;
      offsetMm = m - counts() / countsPerMm;        // keep the current length the same
      prefs.putFloat("cpm4", countsPerMm);
    }
    replyf("OK counts per mm = %.2f", countsPerMm);
    return;
  }
  if (isWord(cmd, "D", nullptr)) {
    if (state == ST_FAULT) { reply("ERR reset first"); return; }
    if (busy()) { reply("ERR busy"); return; }
    if (!arg) { reply("ERR D <power -100..100> <ms up to 500>"); return; }
    float pwr = 0;
    long ms = 200;
    if (sscanf(arg, "%f %ld", &pwr, &ms) < 1) { reply("ERR D <power -100..100> <ms up to 500>"); return; }
    if (ms < 1) ms = 1;
    if (ms > 500) ms = 500;
    setMotor(pwr);
    step = STEP_TEST;
    hhValid = false;
    testUntil = millis() + ms;
    if (testUntil == 0) testUntil = 1;
    updateState();
    replyf("OK motor test %.0f%% for %ld ms, counts now %ld", pwmNow, ms, counts());
    return;
  }
  if (isWord(cmd, "I", nullptr)) {
    imuRequest = IMU_REQ_RESTART;                   // the IMU task resets it and reports back
    reply("OK restarting IMU");
    return;
  }
  if (isWord(cmd, "IC", nullptr)) {
    imuRequest = (arg && arg[0] == '0') ? IMU_REQ_FORGET_CAL : IMU_REQ_SAVE_CAL;
    return;
  }
  if (isWord(cmd, "IMU", nullptr)) {
    imuToUsb = arg && arg[0] == '1';
    reply(imuToUsb ? "OK IM lines on USB" : "OK IM lines off USB");
    return;
  }
  if (isWord(cmd, "C", nullptr)) {                // PC app's clipper permit lease: no relay, just the flag
    permitUntil = (arg && arg[0] == '1') ? millis() + 150 : 0;
    if (permitUntil == 0 && arg && arg[0] == '1') permitUntil = 1;
    return;
  }
  if (isWord(cmd, "V", nullptr)) { reply("ERR no vacuum relay on this board"); return; }
  if (isWord(cmd, "STREAM", nullptr)) { reply("OK (always streaming)"); return; }
  if (isWord(cmd, "HELP", nullptr)) {
    reply("Length: L <mm> | <mm> | LI 1 1/4 | G <mm> | HOME | HOME STOP | ZERO | MOVE <mm> | STOP | R");
    reply("Name: NAME <text> (shown to phones) | NAME? | NAME - (default)");
    reply("Manual homing: H M, J <mm>, H 1 (H 0 cancels)    Old Hall home: HH | HHZERO <mm>/AUTO/0");
    reply("Setup: K/CPM <counts/mm> | BACKLASH <mm> | HALLMODE 0/1 | HALLCAL | TRIGLEN <mm> (after HOME)/AUTO");
    reply("Motor/IMU: D <pwr> <ms> | I | IC | IC 0 | IMU 1/0    Info: STATUS (?) | HALL | HALLLOG 1/0");
    return;
  }
  reply("ERR unknown");
}

void pollSerial() {
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\r') continue;
    if (c == '\n') {
      rxBuf[rxLen] = 0;
      if (isStopLine(rxBuf)) fault("STOP_CMD");     // same as the phone: STOP wins
      else handleLine(rxBuf);
      rxLen = 0;
    }
    else if (rxLen < sizeof(rxBuf) - 1) rxBuf[rxLen++] = c;
    else rxLen = 0;
  }
}

void pollBluetooth() {
  if (bleStopRequested) {
    bleStopRequested = false;
    fault("STOP_CMD");
  }
  char line[CMD_LEN];
  while (xQueueReceive(bleQueue, line, 0) == pdTRUE) handleLine(line);
}

void sendStatus() {
  updateState();
  bool permit = permitUntil != 0 && (long)(permitUntil - millis()) > 0;
  uint16_t flags = (homed ? 1 : 0) | 8 | (state != ST_FAULT ? 16 : 0) | (imuOk() ? 32 : 0) | 64
                 | (permit ? 128 : 0) | (bleConnected ? 256 : 0)
                 | (pwmNow != 0 ? 512 : 0) | (zeroed ? 1024 : 0) | (gcfg.trigManual ? 2048 : 0);
  char buf[140];
  snprintf(buf, sizeof(buf), "ST %.4f %.4f %.4f %.4f %d %d %.2f %.2f %u %u",
           qw, qx, qy, qz, fsr[0], fsr[1], lengthMm(), targetMm, state, flags);
  reply(buf);
}

void sendExtra() {
  char buf[96];
  snprintf(buf, sizeof(buf), "EX %ld %.0f %d %d %d", counts(), pwmNow, fsr[0], fsr[1], fsr[2]);
  reply(buf);
  snprintf(buf, sizeof(buf), "GS %s %.0f %d %.2f %.1f %d %.2f",
           state == ST_FAULT ? "FAULT" : (manualHoming ? "MANUAL" : STEP_NAME[step]),
           hallMv(), zeroed ? 1 : 0, gcfg.trigLen, countsPerMm, gcfg.hallMode ? 1 : 0, gcfg.backlashMm);
  reply(buf);
}

// ---------------------------------------------------------------- Force pads
// One pad read every 1 ms (round robin, so each pad every 3 ms), smoothed as (3 old + 1 new) / 4.
unsigned long lastForceUs = 0;
uint8_t forceNext = 0;
void pollForce() {
  unsigned long now = micros();
  if (now - lastForceUs < 1000) return;
  lastForceUs = now;
  int i = forceNext;
  forceNext = (forceNext + 1) % 3;
  fsr[i] = (3 * fsr[i] + analogRead(PIN_FSR[i])) / 4;
}

// ---------------------------------------------------------------- Setup / loop
void setup() {
  // motor off first: M0 through the PWM channels, M1 held low
  ledcAttach(PIN_MOT1, PWM_FREQ, PWM_BITS);
  ledcAttach(PIN_MOT2, PWM_FREQ, PWM_BITS);
  setMotor(0);

  Serial.setTxBufferSize(1024);                      // must come before begin()
  Serial.begin(115200);
  prefs.begin("hairbarbot", false);
  countsPerMm = prefs.getFloat("cpm4", DEFAULT_COUNTS_PER_MM);   // new key: the old "cpm" was a placeholder
  guardPrefs.begin("hbguard", false);
  loadGuard();

  ESP32Encoder::useInternalWeakPullResistors = puType::up;
  encoder.attachFullQuad(PIN_ENCA, PIN_ENCB);
  encoder.setFilter(250);                            // ignore glitches shorter than ~3 us
  encoder.clearCount();

  pinMode(PIN_HALL, INPUT);
  for (uint8_t p : PIN_FSR) pinMode(p, INPUT);
  analogReadResolution(12);

  // The guard is assumed to be at 1/2" at power-up (not "homed" until HOME confirms it).
  setPosition(GUARD_MIN, GUARD_MIN);
  targetMm = GUARD_MIN;

  startImuTask();                                    // reports "OK IMU started" or an ERR in ~1 s
  setupBluetooth();
  replyf("Counts per mm: %.2f   backlash %.2f mm   hall mode %d%s", countsPerMm, gcfg.backlashMm,
         gcfg.hallMode ? 1 : 0,
         gcfg.hallMode && !gcfg.trigManual ? " (zero length not measured: HOME, calipers, TRIGLEN)" : "");
  reply("HairBarbot guard ready - send HOME, then L <mm> (HELP for all commands)");
  // The guard never homes on its own: the app asks the user, then sends HOME (cutter lifted).
  reply("EVT NEED_HOME (ask the user, lift the cutter off the head, then send HOME)");
}

void loop() {
  pollSerial();
  pollBluetooth();
  pollImu();
  pollHall();
  checkHallPosition();
  pollForce();
  pollPads();
  unsigned long now = millis();
  if (now - lastControlMs >= CONTROL_MS) { lastControlMs = now; controlMotor(); }
  if (now - lastStatusMs >= STATUS_MS) { lastStatusMs = now; sendStatus(); }
  if (now - lastExtraMs >= EXTRA_MS) { lastExtraMs = now; sendExtra(); }
}
