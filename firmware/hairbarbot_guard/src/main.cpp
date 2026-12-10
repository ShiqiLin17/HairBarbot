/*
  HairBarbot guard: Hall-sensor zeroing + BNO055 IMU  (Maker-ESP32, classic ESP32-WROOM-32)
  ==========================================================================================
  WHY: the guard motor's encoder counts MOTOR turns. Slack between the nut and the guard makes the real
  guard length lag the screw when the screw reverses. So:

    EVERY LENGTH CHANGE = ZERO FIRST, THEN MOVE OUT
      1. run in until the Hall sensor sees the magnet (guard near 1/2")
      2. run OUT slowly until the Hall reading crosses its trigger level  -> this is the ZERO (exact,
         because the Hall senses the GUARD itself, and the nut is now pushing outward)
      3. keep going OUT to the new length (counting encoder steps from the zero)
    The last move is always outward, so the slack never ends up in the cut length.
    1/2" (the shortest) = the hard stop: the guard is pushed gently into it.

  ENCODER (Dec 7 encoder test): N20 30:1 gearbox, 7 pulses per motor turn = 210 C1 pulses per screw turn.
  Counted with the ESP32 hardware pulse counter on every edge of C1 and C2 (4x = 844 counts per screw turn,
  about 1178 counts per mm of guard). Counting only C1 rising edges (the old way) drifted up to ~0.13 mm per
  move because of electrical noise on C1/C2 while the motor runs; 4x counting cancels that noise.

  HALL SENSOR on IO35 (the schematic's Hall net). Schematic V4: A1104 switch powered from 5 V, output with a
  10k pull-up to 3.3 V (safe for IO35). An analog 49E-type sensor (no pull-up, powered from 3.3 V) also works.
  At power-up the guard must be at 1/2" (home). The firmware records the Hall reading there: that is the
  reference "what the sensor reads at zero". The first length command (or HALLCAL) then scans the
  sensor once: the guard goes out ~20 mm of motor travel while it records the reading, and works out the
  trigger level. The result is saved in flash, so this happens once.

  IMU (Adafruit BNO055 #2472, I2C as in schematic V4: SDA IO21, SCL IO22, RST IO33, ADR/PS0/PS1 to GND =
  address 0x28). IMUPLUS fusion mode = gyro + accelerometer only, no compass, so the motor and Hall magnets
  can't disturb it. Like any compass-free IMU its heading drifts slowly: send REF again every few minutes.
  At power-up the cutter is assumed to be held on the FOREHEAD: that orientation is recorded as the
  reference (REF). Send REF any time to record it again (hold it on the forehead first).

  Arduino IDE: board "ESP32 Dev Module", library "Adafruit BNO055" (it also installs Adafruit Unified Sensor and
  Adafruit BusIO). PlatformIO: platformio.ini included.
  POWER: motor needs the DC jack (12 V). USB alone runs the ESP32 only.

  SERIAL (115200, one command per line). For people:
    25.4            guard LENGTH 25.4 mm (zero, then move)       L 25.4   same
    LI 1 1/4        length in inches (1-1/4, 1.25, 3/4 ...)
    HOME            go to 1/2" (hard stop)                        ZERO     zero only (stops at the trigger)
    MOVE 5 / MOVE -3  motor test: move by mm from where it is, encoder only (no Hall zero)
    STOP            stop now (also works while moving)
    REF             record the IMU orientation now as the forehead
    STATUS  (or ?)  everything in one block                      HALL     Hall reading now
    HALLCAL         scan the Hall sensor again (goes home first)
    TRIGLEN 13.6    guard length at the trigger, measured with calipers (after ZERO). TRIGLEN AUTO = estimate
    CPM 1178        encoder counts (4x) per mm of real guard travel (saved). Measured Dec 7: 844 per screw
                    turn / 0.716 mm per turn
    STREAM 1 / 0    50 Hz data lines on / off (the Python script turns this on)
    M100 S60 P500   raw motor test: 60% for 500 ms (negative S = shorter)
    HELP
  For programs (also understood): G <mm> = length (the team's app protocol), H = home, P = heartbeat
  (also turns STREAM on), C 0/1 = clipper permit (accepted, clipper not wired), S = stop, R = clear fault.

  OUTPUT LINES
    ST qw qx qy qz fsrA fsrB guard target state flags      50 Hz when streaming (same as the team's firmware)
       state 0 not zeroed, 1 busy (homing/zeroing/moving), 2 ready, 4 fault
       flags 1 position known, 16 drive ok, 32 IMU ok
    GS phase hall_mV zeroed trigLen cpm                     10 Hz when streaming. phase: IDLE HOMING ZEROING MOVING SCAN FAULT
    REF qw qx qy qz                                         forehead reference (power-up, REF)
    EVT CHANGING <from> <to> | EVT ZEROING | EVT ZEROED <mm> | EVT MOVING <mm> | EVT DONE <mm> | EVT HOME <mm>
    DONE | OK <text> | ERR <text> | FAULT <reason>
*/

#include <Arduino.h>
#include <Wire.h>
#include <Preferences.h>
#include <Adafruit_Sensor.h>
#include <Adafruit_BNO055.h>
#include "driver/pulse_cnt.h"   // ESP32 hardware pulse counter for the encoder
#include <functional>

#if !defined(CONFIG_IDF_TARGET_ESP32)
#error "Wrong board: select ESP32 Dev Module (this firmware is for the Maker-ESP32)"
#endif

// ------------------------------------------------------------------ Pins (BarBotSchematicV3 + bench test)
const int MOT_IN1_PIN = 13;   // Motor1 driver (net MOT1)
const int MOT_IN2_PIN = 27;   // Motor1 driver (net MOT2)
const int ENC_A_PIN   = 26;   // encoder C1 (IO26 S pin)
const int ENC_B_PIN   = 25;   // encoder C2 (IO25 S pin)
const int HALL_PIN    = 35;   // Hall sensor OUT (schematic net HALL). Input-only ADC1 pin, no internal pull-up
const int FSR_A_PIN   = 36;   // force pad TOUCH1 (bottom edge, left of center seen from the front)
const int FSR_B_PIN   = 39;   // force pad TOUCH2 (top edge, center). The third pad (IO34) isn't read here.
const int IMU_SDA = 21, IMU_SCL = 22, IMU_RST = 33;   // BNO055 (V4). INT (IO14) is wired but not needed
// IO14 is shared with Motor3: set the board's "Motor and IO Switch" to IO.
const int LED_PIN     = 16;   // onboard LED: on = guard at its length and ready


// ------------------------------------------------------------------ Guard
const float HOME_LEN_MM  = 12.7;    // guard length at the hard stop (1/2"). The guard must be here at power-up
const float GUARD_MAX_MM = 44.45;   // 1-3/4"
const float CPM_DEFAULT  = 1178.0;  // 4x counts per mm of REAL guard travel (Dec 7 test: 844 per screw turn / 0.716 mm)
const bool  MOTOR_REVERSED = false; // set true if a longer command makes the guard shorter
const bool  ENC_REVERSED   = false; // set true if a longer move reports negative counts (M100 S60 P500)

// ------------------------------------------------------------------ Control
const int   PWM_MIN     = 90;
const float KP          = 120.0;    // PWM per mm of error
const float DEADBAND_MM = 0.05;
const unsigned long STALL_MS = 500, SETTLE_MS = 40;
const int   IN_PWM      = 170;      // zeroing: running in toward the magnet
const int   OUT_PWM     = 120;      // zeroing: slow run out across the trigger (same speed as the scan)
const int   STOP_PWM    = 110;      // gentle push into the hard stop at 1/2"
const unsigned long STOP_MS = 300;  // no counts for this long while pushing = at the hard stop
const float SCAN_TRAVEL_MM = 20.0;  // motor travel of the scan (must be more than the slack + the magnet's range)
const float MIN_HALL_RANGE_MV = 150.0;   // home vs far must differ at least this much
const unsigned long STREAM_MS = 20, GS_MS = 100;

// ------------------------------------------------------------------ State
Adafruit_BNO055 bno(55, 0x28, &Wire);   // ADR to GND = 0x28
unsigned long lastImuPollMs = 0;
Preferences prefs;

enum Phase { IDLE, HOMING, ZEROING, MOVING, SCAN, FAULTED };
const char *PHASE_NAME[] = {"IDLE", "HOMING", "ZEROING", "MOVING", "SCAN", "FAULT"};
Phase phase = IDLE;

struct Settings {
  float cpm = CPM_DEFAULT;
  bool  hallCal = false;      // scan done
  float hallHome = 0, hallFar = 0, hallTrig = 0, hallInner = 0;   // mV
  float trigLen = HOME_LEN_MM + 1.0f;   // guard length at the trigger crossing (going out)
  bool  trigManual = false;   // trigLen measured with calipers (TRIGLEN) instead of estimated
  uint8_t countMode = 4;      // 4 = hardware 4x counts. Changes the saved size, so old 1x settings (CPM 164) are dropped
} cfg;

bool posKnown = false;        // encoder count means guard length
bool zeroed = false;          // last zero was good
bool imuFound = false, streamOn = false, atHomeSinceBoot = true;
float hallBoot = 0;           // reading at power-up (guard at home)
float targetMm = HOME_LEN_MM, lenAtLastDone = HOME_LEN_MM;
float qw = 1, qx = 0, qy = 0, qz = 0, rw = 1, rx = 0, ry = 0, rz = 0;   // current + forehead reference
int fsrA = 0, fsrB = 0;
unsigned long lastImuMs = 0, lastStreamMs = 0, lastGsMs = 0, lastFsrMs = 0;
volatile bool abortReq = false;
String rxLine;
const int QLEN = 8;
String cmdQ[QLEN];
int qHead = 0, qTail = 0;
void qPush(const String &l) { int n = (qTail + 1) % QLEN; if (n == qHead) qHead = (qHead + 1) % QLEN; cmdQ[qTail] = l; qTail = n; }
bool qPop(String &l) { if (qHead == qTail) return false; l = cmdQ[qHead]; qHead = (qHead + 1) % QLEN; return true; }
int escSkip = 0;
bool busy = false;

// ------------------------------------------------------------------ Encoder (hardware pulse counter, 4x)
// Every edge of C1 and C2 is counted by the ESP32's PCNT unit (1 us glitch filter), not by interrupts.
// Sign: same as the old 1x count (+ when C1 rises while C2 is low), so MOTOR_REVERSED / ENC_REVERSED keep their meaning.
pcnt_unit_handle_t encUnit = nullptr;
long encOffset = 0;                       // readCount() = hardware count + offset (lets writeCount set any value)
long encRaw() { int v = 0; pcnt_unit_get_count(encUnit, &v); return ENC_REVERSED ? -v : v; }
void encoderSetup() {
  pcnt_unit_config_t uc = {};
  uc.low_limit = -30000; uc.high_limit = 30000; uc.flags.accum_count = 1;   // accumulates past +-30000
  ESP_ERROR_CHECK(pcnt_new_unit(&uc, &encUnit));
  pcnt_glitch_filter_config_t fc = {}; fc.max_glitch_ns = 1000;
  ESP_ERROR_CHECK(pcnt_unit_set_glitch_filter(encUnit, &fc));
  pcnt_chan_config_t ca = {}; ca.edge_gpio_num = ENC_A_PIN; ca.level_gpio_num = ENC_B_PIN;
  pcnt_chan_config_t cb = {}; cb.edge_gpio_num = ENC_B_PIN; cb.level_gpio_num = ENC_A_PIN;
  pcnt_channel_handle_t cha, chb;
  ESP_ERROR_CHECK(pcnt_new_channel(encUnit, &ca, &cha));
  ESP_ERROR_CHECK(pcnt_new_channel(encUnit, &cb, &chb));
  pcnt_channel_set_edge_action(cha, PCNT_CHANNEL_EDGE_ACTION_DECREASE, PCNT_CHANNEL_EDGE_ACTION_INCREASE);
  pcnt_channel_set_level_action(cha, PCNT_CHANNEL_LEVEL_ACTION_KEEP, PCNT_CHANNEL_LEVEL_ACTION_INVERSE);
  pcnt_channel_set_edge_action(chb, PCNT_CHANNEL_EDGE_ACTION_INCREASE, PCNT_CHANNEL_EDGE_ACTION_DECREASE);
  pcnt_channel_set_level_action(chb, PCNT_CHANNEL_LEVEL_ACTION_KEEP, PCNT_CHANNEL_LEVEL_ACTION_INVERSE);
  pcnt_unit_add_watch_point(encUnit, uc.high_limit);
  pcnt_unit_add_watch_point(encUnit, uc.low_limit);
  ESP_ERROR_CHECK(pcnt_unit_enable(encUnit));
  ESP_ERROR_CHECK(pcnt_unit_clear_count(encUnit));
  ESP_ERROR_CHECK(pcnt_unit_start(encUnit));
  pinMode(ENC_A_PIN, INPUT_PULLUP); pinMode(ENC_B_PIN, INPUT_PULLUP);
}
long readCount() { return encRaw() + encOffset; }
void writeCount(long c) { encOffset = c - encRaw(); }
float guardMm() { return readCount() / cfg.cpm; }

// ------------------------------------------------------------------ Motor
int lastP = 9999;                // only touch the PWM hardware when the value changes
void drive(int pwm) {
  pwm = constrain(pwm, -255, 255);
  int p = MOTOR_REVERSED ? -pwm : pwm;
  if (p == lastP) return;
  lastP = p;
  if (p > 0)      { analogWrite(MOT_IN1_PIN, p); analogWrite(MOT_IN2_PIN, 0);  }
  else if (p < 0) { analogWrite(MOT_IN1_PIN, 0); analogWrite(MOT_IN2_PIN, -p); }
  else            { analogWrite(MOT_IN1_PIN, 0); analogWrite(MOT_IN2_PIN, 0);  }
}
void brake() { analogWrite(MOT_IN1_PIN, 255); analogWrite(MOT_IN2_PIN, 255); lastP = 9999; }
void service();
void stopMotor() { brake(); unsigned long t = millis(); while (millis() - t < SETTLE_MS) service(); drive(0); }

// ------------------------------------------------------------------ Hall
float hallMv() {
  long s = 0;
  for (int i = 0; i < 8; i++) s += analogReadMilliVolts(HALL_PIN);
  return s / 8.0f;
}
// "how far toward the magnet" 0 = far, 1 = home (works whichever way the voltage goes)
float hallFrac(float mv) {
  float range = cfg.hallHome - cfg.hallFar;
  if (fabs(range) < 1) return 0;
  return (mv - cfg.hallFar) / range;
}

// ------------------------------------------------------------------ Settings in flash
void saveCfg() {
  prefs.begin("hbguard", false);
  prefs.putBytes("cfg", &cfg, sizeof(cfg));
  prefs.end();
}
void loadCfg() {
  prefs.begin("hbguard", true);
  if (prefs.getBytesLength("cfg") == sizeof(cfg)) prefs.getBytes("cfg", &cfg, sizeof(cfg));
  prefs.end();
}

// ------------------------------------------------------------------ IMU
void setupImu() {
  pinMode(IMU_RST, OUTPUT);                          // hardware reset, then the BNO055 needs ~650 ms to boot
  digitalWrite(IMU_RST, LOW); delay(10); digitalWrite(IMU_RST, HIGH); delay(700);
  Wire.begin(IMU_SDA, IMU_SCL);
  Wire.setClock(100000);                             // 100 kHz: the BNO055 stretches the clock, slower is safer
  imuFound = bno.begin(OPERATION_MODE_IMUPLUS);      // gyro + accelerometer fusion, no magnetometer
  if (!imuFound) { Serial.println("ERR IMU not found (BNO055 I2C: SDA IO21, SCL IO22, Vin 3V3, GND, ADR to GND = 0x28)"); return; }
  bno.setExtCrystalUse(true);                        // the Adafruit board has a 32 kHz crystal
}
void pollImu() {                                     // fusion output runs at 100 Hz: read every 10 ms
  if (!imuFound || millis() - lastImuPollMs < 10) return;
  lastImuPollMs = millis();
  imu::Quaternion q = bno.getQuat();
  float n = q.w() * q.w() + q.x() * q.x() + q.y() * q.y() + q.z() * q.z();
  if (n < 0.5f || n > 1.5f) return;                  // not ready yet (all zeros) or a bad read
  qw = q.w(); qx = q.x(); qy = q.y(); qz = q.z();
  lastImuMs = millis();
}
bool imuOk() { return imuFound && millis() - lastImuMs < 200; }

void recordRef() {
  if (!imuOk()) { Serial.println("ERR no IMU data: REF not recorded"); return; }
  rw = qw; rx = qx; ry = qy; rz = qz;
  Serial.printf("REF %.4f %.4f %.4f %.4f\n", rw, rx, ry, rz);
  Serial.println("OK forehead reference recorded");
}
// orientation relative to the forehead reference, as yaw / pitch / roll (deg), for people
void relativeYpr(float &yaw, float &pitch, float &roll) {
  // q_rel = conj(ref) * q
  float w = rw * qw + rx * qx + ry * qy + rz * qz;
  float x = rw * qx - rx * qw - ry * qz + rz * qy;
  float y = rw * qy + rx * qz - ry * qw - rz * qx;
  float z = rw * qz - rx * qy + ry * qx - rz * qw;
  yaw   = degrees(atan2f(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)));
  float s = 2 * (w * y - z * x);
  pitch = degrees(fabs(s) >= 1 ? copysignf(M_PI / 2, s) : asinf(s));
  roll  = degrees(atan2f(2 * (w * x + y * z), 1 - 2 * (x * x + y * y)));
}

// ------------------------------------------------------------------ Output
int stCode() {
  if (phase == FAULTED) return 4;
  if (busy) return 1;
  return posKnown ? 2 : 0;
}
void sendStream() {
  unsigned long now = millis();
  if (now - lastStreamMs >= STREAM_MS) {
    lastStreamMs = now;
    unsigned flags = (posKnown ? 1 : 0) | (phase != FAULTED ? 16 : 0) | (imuOk() ? 32 : 0);
    Serial.printf("ST %.4f %.4f %.4f %.4f %d %d %.2f %.2f %d %u\n", qw, qx, qy, qz, fsrA, fsrB,
                  guardMm(), targetMm, stCode(), flags);
  }
  if (now - lastGsMs >= GS_MS) {
    lastGsMs = now;
    Serial.printf("GS %s %.0f %d %.2f %.1f\n", PHASE_NAME[phase], hallMv(), zeroed ? 1 : 0, cfg.trigLen, cfg.cpm);
  }
}

// ------------------------------------------------------------------ Serial input (works during moves too)
bool isStopLine(String s) { s.trim(); s.toUpperCase(); return s == "STOP" || s == "S"; }
void readSerialChars() {
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == 27) { escSkip = 2; continue; }
    if (escSkip > 0) { escSkip--; continue; }
    if (c == '\n' || c == '\r') {
      if (rxLine.length() > 0) {
        if (isStopLine(rxLine)) abortReq = true;          // acts at once, also inside a move
        qPush(rxLine);
        rxLine = "";
      }
    } else if (c == 8 || c == 127) { if (rxLine.length()) rxLine.remove(rxLine.length() - 1); }
    else if (c >= 32 && c < 127 && rxLine.length() < 80) rxLine += c;
  }
}

// keeps IMU, pads, serial and the data stream alive, also inside blocking moves
void service() {
  pollImu();
  if (millis() - lastFsrMs >= 5) {
    lastFsrMs = millis();
    fsrA = (3 * fsrA + analogRead(FSR_A_PIN)) / 4;
    fsrB = (3 * fsrB + analogRead(FSR_B_PIN)) / 4;
  }
  readSerialChars();
  if (streamOn) sendStream();
}

// ------------------------------------------------------------------ Motion building blocks
void fault(const char *why) {
  drive(0);
  phase = FAULTED;
  zeroed = false;
  digitalWrite(LED_PIN, LOW);
  Serial.printf("FAULT %s\n", why);
}

// Drive at a fixed PWM until done() is true.
// stallOk: hitting the hard stop (no counts for STOP_MS) counts as done (sets *stalled).
// Returns false on stop request, timeout or an unexpected stall.
bool runPhase(int pwm, std::function<bool()> done, unsigned long timeoutMs, bool stallOk, bool *stalled = nullptr) {
  unsigned long t0 = millis(), lastMoveT = millis();
  long lastC = readCount();
  if (stalled) *stalled = false;
  drive(pwm);
  while (!done()) {
    service();
    if (abortReq) { stopMotor(); Serial.println("ERR stopped"); return false; }
    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    unsigned long still = millis() - lastMoveT;
    if (stallOk && still > STOP_MS) { drive(0); if (stalled) *stalled = true; return true; }
    if (!stallOk && still > STALL_MS) { stopMotor(); fault("STALL (no encoder counts: jam, wiring or no 12 V)"); return false; }
    if (millis() - t0 > timeoutMs) { stopMotor(); fault("TIMEOUT"); return false; }
    delay(1);
  }
  stopMotor();
  return true;
}

// Closed-loop move to a length (mm). Used OUTWARD only after a zero.
bool moveTo(float target, float speedPct = 100) {
  int maxPwm = PWM_MIN + (int)((255 - PWM_MIN) * constrain(speedPct, 1.0f, 100.0f) / 100.0f);
  long lastC = readCount();
  unsigned long lastMoveT = millis(), t0 = millis();
  int corrections = 0, lastSign = 0;
  while (true) {
    service();
    if (abortReq) { stopMotor(); Serial.println("ERR stopped"); return false; }
    float err = target - guardMm();
    if (fabs(err) <= DEADBAND_MM) {
      brake();
      unsigned long t = millis(); while (millis() - t < SETTLE_MS) service();
      lastSign = 0;
      if (fabs(target - guardMm()) <= DEADBAND_MM || ++corrections > 5) break;
      lastMoveT = millis();
      continue;
    }
    int sign = err > 0 ? 1 : -1;
    if (lastSign != 0 && sign != lastSign) { brake(); unsigned long t = millis(); while (millis() - t < SETTLE_MS) service(); lastMoveT = millis(); }
    lastSign = sign;
    drive(sign * constrain((int)(KP * fabs(err)), PWM_MIN, maxPwm));
    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    else if (millis() - lastMoveT > STALL_MS) { stopMotor(); fault("STALL during move (jam, wiring or no 12 V)"); return false; }
    if (millis() - t0 > 15000) { stopMotor(); fault("TIMEOUT during move"); return false; }
    delay(1);
  }
  drive(0);   // the M4 screw holds the guard without power
  return true;
}

// ------------------------------------------------------------------ Home (1/2" = hard stop)
bool goHome() {
  phase = HOMING;
  Serial.println("EVT HOMING");
  bool stalled;
  if (cfg.hallCal) {   // fast until the magnet is near, then gentle into the stop
    if (!runPhase(-IN_PWM, [] { return hallFrac(hallMv()) > 0.6f; }, 15000, true, &stalled)) return false;
  }
  if (!runPhase(-STOP_PWM, [] { return false; }, 20000, true, &stalled)) return false;   // until the hard stop
  drive(0);
  writeCount(lround(HOME_LEN_MM * cfg.cpm));
  posKnown = true;
  zeroed = false;   // at home, but the nut is pulling: the next length change zeroes again
  float mv = hallMv();
  if (cfg.hallCal && hallFrac(mv) < 0.5f)
    Serial.printf("ERR at the hard stop but the Hall reads %.0f mV (home was %.0f): magnet moved? Run HALLCAL\n", mv, cfg.hallHome);
  Serial.printf("EVT HOME %.2f\n", HOME_LEN_MM);
  return true;
}

// ------------------------------------------------------------------ Hall scan (learn the trigger level)
const int SCAN_MAX = 600;
float scanMv[SCAN_MAX];
long  scanC[SCAN_MAX];

bool hallScan() {
  phase = SCAN;
  Serial.println("EVT SCAN (learning the Hall sensor: the guard goes home, then out ~20 mm of motor travel)");
  bool stalled;
  if (!runPhase(-STOP_PWM, [] { return false; }, 20000, true, &stalled)) return false;   // into the hard stop
  drive(0);
  delay(100);
  float home = hallMv();
  writeCount(lround(HOME_LEN_MM * cfg.cpm));
  long c0 = readCount();
  long travel = lround(SCAN_TRAVEL_MM * cfg.cpm);
  long step = max(1L, travel / (SCAN_MAX - 1));
  int n = 0;
  long nextC = c0;
  if (!runPhase(OUT_PWM, [&] {
        long c = readCount();
        if (c >= nextC && n < SCAN_MAX) { scanC[n] = c; scanMv[n] = hallMv(); n++; nextC = c + step; }
        return c - c0 >= travel;
      }, 20000, false)) return false;
  // far level = average of the last 10% of the samples
  int k0 = n - max(5, n / 10);
  float far = 0; for (int i = k0; i < n; i++) far += scanMv[i]; far /= (n - k0);
  float range = home - far;
  if (fabs(range) < MIN_HALL_RANGE_MV) {
    Serial.printf("ERR Hall: home %.0f mV vs far %.0f mV, no magnet seen. Check the wiring (IO35, 3.3V, GND, pull-up "
                  "for A1104), the magnet side facing the sensor, and that the guard was at 1/2\"\n", home, far);
    phase = IDLE;
    return false;
  }
  float trig = far + 0.5f * range, inner = far + 0.75f * range, first = home - 0.05f * range;
  int iFirst = -1, iTrig = -1;
  for (int i = 0; i < n; i++) {
    float f = (scanMv[i] - far) / range;              // 1 at home .. 0 far
    if (iFirst < 0 && f < 0.95f) iFirst = i;
    if (iTrig < 0 && f < 0.5f) { iTrig = i; break; }
  }
  (void)first;
  if (iTrig < 0) { Serial.println("ERR Hall: the reading never crossed half way. Nothing saved."); phase = IDLE; return false; }
  float xAuto = (scanC[iTrig] - scanC[iFirst]) / cfg.cpm;
  bool stepLike = xAuto < 0.15f;
  cfg.hallHome = home; cfg.hallFar = far; cfg.hallTrig = trig; cfg.hallInner = inner; cfg.hallCal = true;
  if (!cfg.trigManual) cfg.trigLen = HOME_LEN_MM + xAuto;
  saveCfg();
  // we crossed the trigger going out: that is a zero. Re-base the count on it.
  long now = readCount();
  writeCount(lround(cfg.trigLen * cfg.cpm) + (now - scanC[iTrig]));
  posKnown = true; zeroed = true; atHomeSinceBoot = false;
  Serial.printf("HALL home %.0f mV, far %.0f mV, trigger %.0f mV, trigger at %.2f mm (%s)\n", home, far, trig,
                cfg.trigLen, cfg.trigManual ? "measured" : "estimated");
  if (stepLike && !cfg.trigManual)
    Serial.println("NOTE the reading jumps like a switch (A1104): measure the trigger length once: ZERO, then calipers, then TRIGLEN <mm>");
  phase = IDLE;
  return true;
}

// ------------------------------------------------------------------ Zero (in to the magnet, out across the trigger)
bool zeroGuard() {
  if (!cfg.hallCal) return hallScan();                  // first time: the scan (from the hard stop) is also the zero
  phase = ZEROING;
  Serial.println("EVT ZEROING");
  bool stalled;
  // 1. in until the magnet is close (or the hard stop)
  if (!runPhase(-IN_PWM, [] { return hallFrac(hallMv()) > 0.75f; }, 15000, true, &stalled)) return false;
  if (stalled && hallFrac(hallMv()) < 0.6f) {
    fault("ZERO: at the hard stop but the Hall doesn't see the magnet (check sensor/magnet, then HALLCAL)");
    return false;
  }
  // 2. out slowly until the reading crosses the trigger: the nut now pushes the guard outward
  if (!runPhase(OUT_PWM, [] { return hallFrac(hallMv()) < 0.5f; }, 15000, false)) return false;
  writeCount(lround(cfg.trigLen * cfg.cpm));
  posKnown = true; zeroed = true; atHomeSinceBoot = false;
  Serial.printf("EVT ZEROED %.2f\n", cfg.trigLen);
  return true;
}

// ------------------------------------------------------------------ Length change
bool setLength(float target) {
  if (phase == FAULTED) { Serial.println("ERR fault: send R to clear it first"); return false; }
  if (target < HOME_LEN_MM - 0.05f || target > GUARD_MAX_MM + 0.05f) {
    Serial.printf("ERR %.2f mm is outside %.2f to %.2f mm\n", target, HOME_LEN_MM, GUARD_MAX_MM);
    return false;
  }
  target = constrain(target, HOME_LEN_MM, GUARD_MAX_MM);
  bool homeTarget = target <= HOME_LEN_MM + 0.05f;
  if (!homeTarget && cfg.hallCal && target < cfg.trigLen + 0.2f) {
    Serial.printf("ERR %.2f mm: lengths between 1/2\" (%.2f) and the trigger (%.2f) can't be set outward. Use HOME or %.2f+\n",
                  target, HOME_LEN_MM, cfg.trigLen, cfg.trigLen + 0.2f);
    return false;
  }
  busy = true; abortReq = false;
  digitalWrite(LED_PIN, LOW);
  float from = posKnown ? guardMm() : NAN;
  targetMm = target;
  Serial.printf("EVT CHANGING %.2f %.2f\n", from, target);
  bool ok;
  if (homeTarget) ok = goHome();
  else {
    ok = zeroGuard();
    if (ok && guardMm() > target + DEADBAND_MM) ok = zeroGuard();   // the first-time scan ends ~24 mm out: zero again
    if (ok && target < cfg.trigLen + 0.2f) {
      Serial.printf("ERR %.2f mm is inside the trigger (%.2f): stopped at the trigger\n", target, cfg.trigLen);
      ok = false;
    }
    if (ok) {
      phase = MOVING;
      Serial.printf("EVT MOVING %.2f\n", target);
      ok = moveTo(target + 0.8f * DEADBAND_MM);   // always approaching outward: aim a hair long so it stops centred
    }
  }
  busy = false;
  if (phase != FAULTED) phase = IDLE;
  if (ok) {
    lenAtLastDone = guardMm();
    Serial.printf("EVT DONE %.2f\n", lenAtLastDone);
    Serial.println("DONE");
    digitalWrite(LED_PIN, HIGH);
  }
  return ok;
}

// ------------------------------------------------------------------ Commands
// inches: "1.25", "1 1/4", "1-1/4", "3/4"
bool parseInches(String t, float &in) {
  t.replace("\"", ""); t.replace("IN", ""); t.replace("-", " "); t.trim();
  if (!t.length()) return false;
  const char *c = t.c_str(); int len = t.length(), n; float w, a, b;
  n = -1; if (sscanf(c, "%f %f / %f %n", &w, &a, &b, &n) == 3 && n == len && b > 0) { in = w + a / b; return true; }
  n = -1; if (sscanf(c, "%f / %f %n", &a, &b, &n) == 2 && n == len && b > 0) { in = a / b; return true; }
  n = -1; if (sscanf(c, "%f %n", &w, &n) == 1 && n == len) { in = w; return true; }
  return false;
}
bool parseMm(String t, float &mm) {
  t.trim(); int n = -1;
  return sscanf(t.c_str(), "%f %n", &mm, &n) == 1 && n == (int)t.length();
}

void printStatus() {
  float y, p, r; relativeYpr(y, p, r);
  float mv = hallMv();
  Serial.println("---- STATUS");
  Serial.printf("guard %.2f mm (%.3f in)  target %.2f  phase %s  %s\n", guardMm(), guardMm() / 25.4, targetMm,
                PHASE_NAME[phase], zeroed ? "zeroed" : (posKnown ? "position from power-up (home)" : "position unknown"));
  Serial.printf("hall %.0f mV  (%.0f%% toward home)  power-up %.0f  learned: %s home %.0f far %.0f trigger %.0f\n",
                mv, 100 * hallFrac(mv), hallBoot, cfg.hallCal ? "yes" : "NO", cfg.hallHome, cfg.hallFar, cfg.hallTrig);
  Serial.printf("trigger length %.2f mm (%s)  counts/mm %.1f\n", cfg.trigLen, cfg.trigManual ? "measured" : "estimated", cfg.cpm);
  Serial.printf("IMU %s  vs forehead: yaw %+.1f  pitch %+.1f  roll %+.1f deg\n", imuOk() ? "ok" : "MISSING", y, p, r);
  Serial.printf("force pads %d %d\n", fsrA, fsrB);
  Serial.println("----");
}

// ------------------------------------------------------------------ Motor test: relative move, encoder only
// MOVE <mm> (+ = longer, - = shorter): no Hall zeroing, so it tests the motor + encoder + screw alone.
// Answers "MOVED <asked mm> <encoder mm>" then "DONE". HOME first so the count starts at 1/2".
void moveBy(String arg) {
  float d;
  if (!parseMm(arg, d)) { Serial.println("ERR MOVE <mm>, e.g. MOVE 5 or MOVE -3"); return; }
  if (phase == FAULTED) { Serial.println("ERR fault: send R to clear it first"); return; }
  float from = guardMm(), target = from + d;
  if (target < HOME_LEN_MM + 0.2f || target > GUARD_MAX_MM) {
    Serial.printf("ERR MOVE %.2f would end at %.2f mm, outside %.2f to %.2f. Use HOME for 1/2\"\n", d, target, HOME_LEN_MM + 0.2f, GUARD_MAX_MM);
    return;
  }
  busy = true; abortReq = false; phase = MOVING; zeroed = false; targetMm = target;
  Serial.printf("EVT MOVING %.2f\n", target);
  bool ok = moveTo(target);
  busy = false; if (phase != FAULTED) phase = IDLE;
  if (ok) {
    lenAtLastDone = guardMm();
    Serial.printf("MOVED %.3f %.3f\n", d, guardMm() - from);
    Serial.printf("EVT DONE %.2f\n", lenAtLastDone);
    Serial.println("DONE");
  }
}

void printHelp() {
  Serial.println("Length:  25.4 | L 25.4 | LI 1 1/4 (inches) | HOME (1/2\") | ZERO | STOP");
  Serial.println("Motor test: MOVE <mm> (relative, encoder only, no Hall zero; + = longer)");
  Serial.println("IMU:     REF (record forehead now)");
  Serial.println("Info:    STATUS (?) | HALL | STREAM 1/0");
  Serial.println("Setup:   HALLCAL | TRIGLEN <mm> (calipers, after ZERO) | TRIGLEN AUTO | CPM <4x counts/mm, ~1178> | M100 S60 P500");
  Serial.println("Every length change: in to the Hall magnet, out across the trigger (zero), then out to the length.");
}

void handleCommand(String cmd) {
  cmd.trim(); cmd.toUpperCase();
  if (!cmd.length()) return;
  float v;
  if (cmd == "STOP" || cmd == "S") { drive(0); Serial.println("OK stopped"); return; }
  if (cmd == "P") { streamOn = true; return; }                  // heartbeat from a program: stream data
  if (cmd.startsWith("C ") || cmd == "C") return;               // clipper permit: accepted, not wired here
  if (parseMm(cmd, v)) { setLength(v); return; }                // bare number = length in mm
  if (cmd.startsWith("L ") && parseMm(cmd.substring(2), v)) { setLength(v); return; }
  if (cmd.startsWith("G ") && parseMm(cmd.substring(2), v)) {   // team app protocol: re-sent often
    if (fabs(v - targetMm) >= 0.5f || (!zeroed && fabs(v - HOME_LEN_MM) > 0.05f)) setLength(v);
    return;
  }
  if (cmd.startsWith("LI ")) {
    if (parseInches(cmd.substring(3), v)) setLength(v * 25.4f);
    else Serial.println("ERR inches: e.g. LI 1 1/4, LI 0.75, LI 3/4");
    return;
  }
  if (cmd == "HOME" || cmd == "H") { setLength(HOME_LEN_MM); return; }
  if (cmd.startsWith("MOVE")) { moveBy(cmd.substring(4)); return; }
  if (cmd == "ZERO") {
    busy = true; abortReq = false;
    bool ok = zeroGuard();
    busy = false; if (phase != FAULTED) phase = IDLE;
    if (ok) { targetMm = guardMm(); Serial.printf("OK zeroed: guard at the trigger, %.2f mm. Measure it, then TRIGLEN <mm> if it differs\n", guardMm()); }
    return;
  }
  if (cmd == "HALLCAL") {
    busy = true; abortReq = false;
    bool ok = hallScan();
    busy = false; if (phase != FAULTED) phase = IDLE;
    if (ok) Serial.println("OK Hall sensor learned and saved");
    return;
  }
  if (cmd.startsWith("TRIGLEN")) {
    String a = cmd.substring(7); a.trim();
    if (a == "AUTO") { cfg.trigManual = false; saveCfg(); Serial.println("OK trigger length will be estimated at the next HALLCAL"); }
    else if (parseMm(a, v) && v > HOME_LEN_MM && v < HOME_LEN_MM + 10) {
      bool atTrig = zeroed && fabs(guardMm() - cfg.trigLen) < 0.1f;
      cfg.trigLen = v; cfg.trigManual = true; saveCfg();
      if (atTrig) writeCount(lround(v * cfg.cpm));
      Serial.printf("OK trigger length %.2f mm (saved)\n", v);
    } else Serial.println("ERR TRIGLEN <mm>: the guard length at the trigger, e.g. TRIGLEN 13.6");
    return;
  }
  if (cmd.startsWith("CPM")) {
    if (parseMm(cmd.substring(3), v) && v > 100 && v < 5000) {
      float mm = guardMm(); cfg.cpm = v; saveCfg(); writeCount(lround(mm * cfg.cpm));
      Serial.printf("OK %.1f counts/mm (saved)\n", v);
    } else Serial.printf("counts/mm %.1f   (CPM <value> to change)\n", cfg.cpm);
    return;
  }
  if (cmd == "REF") { recordRef(); return; }
  if (cmd == "REF?") { Serial.printf("REF %.4f %.4f %.4f %.4f\n", rw, rx, ry, rz); return; }
  if (cmd == "STREAM 1" || cmd == "STREAM ON") { streamOn = true; Serial.println("OK stream on"); return; }
  if (cmd == "STREAM 0" || cmd == "STREAM OFF") { streamOn = false; Serial.println("OK stream off"); return; }
  if (cmd == "STATUS" || cmd == "?") { printStatus(); return; }
  if (cmd == "HALL") { float mv = hallMv(); Serial.printf("HALL %.0f mV (%.0f%% toward home)\n", mv, 100 * hallFrac(mv)); return; }
  if (cmd == "R") { if (phase == FAULTED) phase = IDLE; Serial.println("OK fault cleared (next length change zeroes first)"); return; }
  if (cmd == "HELP") { printHelp(); return; }
  if (cmd.startsWith("M100")) {
    int i = cmd.indexOf('S'), j = cmd.indexOf('P');
    float s = i >= 0 ? cmd.substring(i + 1).toFloat() : 50, ms = j >= 0 ? cmd.substring(j + 1).toFloat() : 500;
    long c0 = readCount();
    drive((int)(constrain(s, -100.0f, 100.0f) * 2.55f));
    unsigned long t = millis(); while (millis() - t < (unsigned long)ms) service();
    stopMotor();
    zeroed = false;
    Serial.printf("OK M100: %ld counts (%.2f mm). Position is no longer exact: next length change zeroes.\n",
                  readCount() - c0, (readCount() - c0) / cfg.cpm);
    return;
  }
  Serial.println("ERR unknown command. HELP");
}

// ------------------------------------------------------------------ Setup / loop
void setup() {
  Serial.begin(115200);
  pinMode(MOT_IN1_PIN, OUTPUT); pinMode(MOT_IN2_PIN, OUTPUT); drive(0);
  encoderSetup();
  pinMode(HALL_PIN, INPUT);
  pinMode(LED_PIN, OUTPUT); digitalWrite(LED_PIN, LOW);
  analogReadResolution(12);
  loadCfg();
  delay(300);
  Serial.println("HairBarbot guard: Hall zeroing + IMU. Assuming: guard at 1/2\" and cutter on the forehead.");
  // 1. Hall reference at home (power-up)
  hallBoot = hallMv();
  writeCount(lround(HOME_LEN_MM * cfg.cpm));
  posKnown = true; atHomeSinceBoot = true; targetMm = HOME_LEN_MM;
  Serial.printf("HALLBOOT %.0f mV (guard at 1/2\" = %.2f mm)\n", hallBoot, HOME_LEN_MM);
  if (cfg.hallCal) {
    if (hallFrac(hallBoot) < 0.6f)
      Serial.printf("ERR Hall reads %.0f mV but home was %.0f mV: the guard isn't at 1/2\"? Send HOME (or HALLCAL)\n", hallBoot, cfg.hallHome);
  } else Serial.println("NOTE Hall sensor not learned yet: the first length command scans it (needs 12 V, guard at 1/2\")");
  // 2. IMU, forehead reference
  setupImu();
  unsigned long t = millis();
  while (imuFound && millis() - t < 1500) { pollImu(); delay(2); }   // let the fusion settle
  if (imuOk()) recordRef();
  printHelp();
}

void loop() {
  service();
  String l;
  if (qPop(l)) { abortReq = false; handleCommand(l); }
  delay(1);
}
