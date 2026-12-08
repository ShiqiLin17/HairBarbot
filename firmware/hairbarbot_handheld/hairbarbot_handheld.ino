/*
  HairBarbot cutter - full firmware for the Maker-ESP32 (classic ESP32-WROOM-32, onboard motor driver)
  ======================================================================================================
  This is the firmware for a real haircut. It runs the guard the same way as the team's bench test
  (firmware/guard_test_maker_esp32, which got the mechanism working on the breadboard): same board, pins,
  motor direction, quadrature encoder, homing and position loop. On top of that it adds what the product
  needs: the IMU, the force pads, the trigger, the E-stop, the clipper relay, and the serial link to the
  laptop controller (pc/app.py), which decides WHERE on the head the cutter is and what length that spot
  needs (see docs/cutter-tracking.md).

  The user picks the cutter up and places it on the head, spot by spot. The laptop sends the guard length
  for each spot ("G <mm>") and allows the clipper ("C 1") only when everything checks out. This board
  moves the guard, reads the sensors, and has the final say on the clipper.

  Arduino IDE: board "ESP32 Dev Module" (esp32 by Espressif). The Maker-ESP32's USB-serial chip carries
  Serial over the Micro USB port. Library Manager: "Adafruit BNO08x" (+ its dependencies).
  POWER: the motor driver runs from the DC jack (6-16 V; the team uses a 6 V adapter: the 12 V N20 runs at
  about half speed). USB alone runs the ESP32 only.

  Serial (USB): 115200 baud, one command per line
    PC -> board
      P            heartbeat (any line counts)
      H            home the guard with the switch (replies HOMED + DONE)
      G <mm>       guard target length (ignored until homed; clamped to GUARD_MIN..GUARD_MAX)
      C 1 | C 0    clipper permit. "C 1" is a LEASE: re-send at least every 150 ms or the clipper turns off.
                   The clipper also needs the trigger held AND both force pads pressed.
      V 1 | V 0    vacuum relay on/off (only if PIN_VACUUM is wired)
      S            stop now (fault: clipper off, guard stops)
      R            reset fault (only if the E-stop is released)
      ?            print one status line now
    board -> PC (50 Hz)
      ST qw qx qy qz fsrA fsrB guard target state flags
         qw..qz    = cutter orientation (BNO085 game rotation vector)
         fsrA fsrB = force pads, raw ADC 0..4095 (higher = pressed harder)
         state     : 0 NOT_HOMED, 1 HOMING, 2 READY, 4 FAULT
         flags     : 1 homed, 2 clipper on, 4 vacuum on, 8 E-stop OK, 16 guard drive OK,
                     32 IMU OK, 64 trigger held, 128 permit active
      OK | DONE | HOMED | ERR <text> | FAULT <reason>

  !! The schematic (BarBotSchematicV3) has no trigger, E-stop or clipper relay yet. Until they're added,
  !! the board can't switch the Flowbee: it lights the onboard LED (IO16) when cutting is allowed at this
  !! spot, and the user runs the Flowbee by hand. Add the relay, trigger and E-stop before testing on a person.

  SAFETY LAYERS IN THIS FILE (the laptop adds "wrong spot", face/ear and tags-vs-IMU checks on top):
    1. E-stop: hardware cuts clipper power directly (wiring). This board also sees it.
    2. Trigger (dead-man): clipper runs only while the trigger is held. Wire its second contact in series
       with the clipper relay too, so this works even if the code freezes.
    3. Permit lease: if the laptop stops renewing "C 1" for 150 ms, the clipper turns off.
    4. Force pads: clipper runs only while BOTH pads are pressed (cutter on the head).
    5. Guard limits + home switch check: the switch must never click during a normal move.
    6. Jam check: motor driven but the encoder doesn't move -> fault.
    7. Fault: clipper off, motor stopped (the lead screw holds the guard where it is).
*/

#include <SPI.h>
#include <Adafruit_BNO08x.h>
#include "soc/gpio_reg.h"   // fast GPIO read inside the encoder interrupt

#if !defined(CONFIG_IDF_TARGET_ESP32)
#error "Wrong board: select Tools > Board > esp32 > ESP32 Dev Module (this firmware is for the Maker-ESP32)"
#endif

// ---------------------------------------------------------------- Pins
// From the "BarBot Cutter Electronics" schematic (BarBotSchematicV3, Nov 27) and the bench test:
const int MOT_IN1_PIN = 13;   // Motor1 driver input 1 (net MOT1)
const int MOT_IN2_PIN = 27;   // Motor1 driver input 2 (net MOT2)
const int ENC_A_PIN   = 26;   // encoder C1 (net ENCA)
const int ENC_B_PIN   = 25;   // encoder C2 (net ENCB)
const int FSR_A_PIN   = 36;   // force sensor 1 (TOUCH1): FSR to 3.3V, resistor to GND
const int FSR_B_PIN   = 39;   // force sensor 2 (TOUCH2)
const int FSR_C_PIN   = 34;   // force sensor 3 (TOUCH3), used only if USE_THIRD_PAD is true
const bool USE_THIRD_PAD = false;   // true: all three pads must press (pad B reports the lower of 2 and 3)
// BNO085 on SPI (PS0/PS1 tied to 3.3V in the schematic):
const int IMU_SCK = 18, IMU_MISO = 19, IMU_MOSI = 23, IMU_CS = 5, IMU_INT = 14, IMU_RST = 33;
// IO14 doubles as a Motor3 pin: set the board's "Motor and IO Switch" to IO for M3.

// Home sensor at the short end: the team's Waveshare Hall Sensor module (49E Hall + LM393 comparator, DOUT pin)
// on IO35. A magnet on the guard reaches it at the guard's shortest position, so every homing ends at the same spot.
// Power the module from 3.3 V (NOT 5 V: DOUT would then swing to 5 V, too much for the ESP32). The module has its
// own output pull-up and a DOUT LED; the blue trimmer sets how close the magnet must be. The 49E reacts to one
// magnet pole, so if the LED never lights, flip the magnet over.
// Other options: 32 = mechanical switch to GND (bench test); -1 = no sensor, home on the hard stop.
const int HOME_PIN    = 35;
// Which level DOUT reads when the magnet is there. Check it: send ? with the magnet away, then with it at the
// sensor. The reply line "HOME_SENSOR ..." must say "magnet" only when it's there; if it's backwards, set false.
const bool HOME_ACTIVE_LOW = true;
const int   HOME_STOP_PWM = 110;           // gentle push into the hard stop (spares the N20 gearbox)
const unsigned long HOME_STOP_MS = 300;    // no encoder counts for this long = at the hard stop

// Not in the schematic yet. -1 = not wired. While they are -1:
//   - no trigger: the board treats the trigger as held
//   - no E-stop input: there is no E-stop (add one before any test on a person)
//   - no clipper relay: the board can't switch the Flowbee. The onboard LED (IO16) lights instead when
//     cutting is allowed here; the user runs the Flowbee and cuts only while it's lit.
// When you add them, pick free pins (e.g. IO4, IO17, IO21, IO22) and avoid IO0/2/12/15 (boot pins).
const int PIN_TRIGGER = -1;   // handle trigger, NO -> GND, held = LOW
const int PIN_ESTOP   = -1;   // E-stop contact B (NC chain to GND). LOW = OK, HIGH = pressed
const int PIN_CLIPPER = -1;   // clipper relay control (through E-stop contact A and trigger contact 2)
const int PIN_VACUUM  = -1;   // vacuum relay
const int PIN_OK_LED  = 16;   // onboard LED (net IO_16/LED): on = cutting allowed at this spot

const bool RELAY_ACTIVE_LOW = false;   // set true if your relay turns on with a LOW input
// false only while the IMU isn't wired yet (bench mode: python app.py --port ... --bench).
// Set back to true once the BNO085 is connected.
const bool REQUIRE_IMU = false;

static_assert(ENC_B_PIN < 32, "ENC_B_PIN must be GPIO0-31 for the fast register read");

// ---------------------------------------------------------------- Guard mechanics (from the bench test)
const float LEAD_MM    = 0.7;     // M4 thread
const float GEAR_RATIO = 100.0;   // MEASURE (copy the value you found with M92 in the bench test)
const float ENC_PPR    = 7.0;     // MEASURE
const float COUNTS_PER_MM = ENC_PPR * GEAR_RATIO / LEAD_MM;
const float HOME_MM    = 12.2;    // MEASURE: guard length where the Hall sensor triggers (magnet at the sensor)
const float GUARD_MIN  = 13.0;    // about 1/2": just past the home switch. Keep in step with pc/config.py
const float GUARD_MAX  = 25.0;    // limit for now (bench test). Keep in step with pc/config.py
const bool  MOTOR_REVERSED = true;   // tested on the bench
const bool  ENC_REVERSED   = false;  // tested on the bench

// ---------------------------------------------------------------- Control (from the bench test)
const int   PWM_MIN     = 90;
const float KP          = 120.0;   // PWM per mm of error
const float DEADBAND_MM = 0.05;
const unsigned long STALL_MS  = 500;
const unsigned long SETTLE_MS = 40;
const int   HOME_FAST_PWM  = 200;
const int   HOME_SLOW_PWM  = PWM_MIN + 20;
const float HOME_BACKOFF_MM = 1.0;
const unsigned long HOME_TIMEOUT_MS = 15000;

// ---------------------------------------------------------------- Safety / timing
const int   FSR_MIN_FW = 300;      // both pads above this for the clipper (the laptop uses its own, higher, threshold)
const unsigned long LEASE_MS = 150, STATUS_MS = 20, HEARTBEAT_MS = 400;

// ---------------------------------------------------------------- State
Adafruit_BNO08x bno(IMU_RST);
sh2_SensorValue_t sensorValue;

enum { ST_NOT_HOMED = 0, ST_HOMING = 1, ST_READY = 2, ST_FAULT = 4 };
uint8_t state = ST_NOT_HOMED;
bool homed = false, clipperOn = false, vacuumOn = false, imuFound = false, driveOk = true;
volatile bool estopTripped = false;
unsigned long lastRxMs = 0, lastStatusMs = 0, permitUntil = 0, lastImuMs = 0, lastSensorMs = 0;
float targetMm = GUARD_MAX;
float qw = 1, qx = 0, qy = 0, qz = 0;
int fsrA = 0, fsrB = 0;
char rxBuf[64];
uint8_t rxLen = 0;

// guard loop
int lastSign = 0;                 // direction of the last drive command
bool arrived = true;              // within the deadband and braked
long lastEncCount = 0;
unsigned long lastEncMoveMs = 0, settleUntil = 0;

// ---------------------------------------------------------------- Encoder (quadrature, 1x on C1 rising)
volatile long encCount = 0;
portMUX_TYPE encMux = portMUX_INITIALIZER_UNLOCKED;

void IRAM_ATTR encoderISR() {
  bool b = (REG_READ(GPIO_IN_REG) >> ENC_B_PIN) & 1;
  int step = b ? -1 : 1;
  if (ENC_REVERSED) step = -step;
  portENTER_CRITICAL_ISR(&encMux);
  encCount += step;
  portEXIT_CRITICAL_ISR(&encMux);
}
long readCount() { portENTER_CRITICAL(&encMux); long c = encCount; portEXIT_CRITICAL(&encMux); return c; }
void writeCount(long c) { portENTER_CRITICAL(&encMux); encCount = c; portEXIT_CRITICAL(&encMux); }
float guardMm() { return readCount() / COUNTS_PER_MM; }

void IRAM_ATTR estopISR() {
  if (PIN_CLIPPER >= 0) digitalWrite(PIN_CLIPPER, RELAY_ACTIVE_LOW ? HIGH : LOW);
  estopTripped = true;
}

// ---------------------------------------------------------------- Helpers
bool estopOk() { return PIN_ESTOP < 0 || digitalRead(PIN_ESTOP) == LOW; }
bool triggerHeld() { return PIN_TRIGGER < 0 || digitalRead(PIN_TRIGGER) == LOW; }
bool imuOk() { return imuFound && millis() - lastImuMs < 200; }
bool padsPressed() { return fsrA > FSR_MIN_FW && fsrB > FSR_MIN_FW; }
bool homeRaw() { return digitalRead(HOME_PIN) == (HOME_ACTIVE_LOW ? LOW : HIGH); }
bool homePressed() { if (HOME_PIN < 0) return false; if (!homeRaw()) return false; delay(1); return homeRaw(); }
void relay(int pin, bool on) { if (pin >= 0) digitalWrite(pin, (on ^ RELAY_ACTIVE_LOW) ? HIGH : LOW); }
void setClipper(bool on) {
  clipperOn = on;
  relay(PIN_CLIPPER, on);
  if (PIN_OK_LED >= 0) digitalWrite(PIN_OK_LED, on ? HIGH : LOW);
}
void setVacuum(bool on) { vacuumOn = on && PIN_VACUUM >= 0; relay(PIN_VACUUM, vacuumOn); }
float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }

// ---------------------------------------------------------------- Motor (same as the bench test)
// pwm: -255 (shorter, full) .. 0 (coast) .. +255 (longer, full)
void drive(int pwm) {
  pwm = constrain(pwm, -255, 255);
  int p = MOTOR_REVERSED ? -pwm : pwm;
  if (p > 0)      { analogWrite(MOT_IN1_PIN, p); analogWrite(MOT_IN2_PIN, 0);  }
  else if (p < 0) { analogWrite(MOT_IN1_PIN, 0); analogWrite(MOT_IN2_PIN, -p); }
  else            { analogWrite(MOT_IN1_PIN, 0); analogWrite(MOT_IN2_PIN, 0);  }
}
void brake() { analogWrite(MOT_IN1_PIN, 255); analogWrite(MOT_IN2_PIN, 255); }
void stopMotor() { brake(); delay(SETTLE_MS); drive(0); lastSign = 0; arrived = true; }

void fault(const char* why) {
  setClipper(false);
  setVacuum(false);
  permitUntil = 0;
  stopMotor();
  targetMm = guardMm();             // don't fight a jam; the lead screw holds the guard
  if (state != ST_FAULT) {
    state = ST_FAULT;
    Serial.print(F("FAULT "));
    Serial.println(why);
  }
}

// ---------------------------------------------------------------- Homing (blocking, same steps as G28)
bool runUntilHome(int pwm, bool untilPressed, long needCounts, unsigned long timeoutMs) {
  unsigned long t0 = millis(), lastMoveT = millis();
  long start = readCount(), lastC = start;
  drive(pwm);
  while (true) {
    if (untilPressed ? homePressed() : labs(readCount() - start) >= needCounts) break;
    if (!estopOk()) { stopMotor(); fault("ESTOP"); return false; }
    if (Serial.available() && Serial.peek() == 'S') { Serial.read(); stopMotor(); fault("STOP_CMD"); return false; }
    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    if (millis() - lastMoveT > STALL_MS) { stopMotor(); fault("HOME_STALL"); return false; }
    if (millis() - t0 > timeoutMs)       { stopMotor(); fault("HOME_TIMEOUT"); return false; }
    delay(1);
  }
  stopMotor();
  return true;
}

// No switch: push gently toward the short end until the encoder stops moving.
bool runToStop(int pwm, unsigned long timeoutMs) {
  unsigned long t0 = millis(), lastMoveT = millis();
  long lastC = readCount();
  drive(pwm);
  while (true) {
    if (!estopOk()) { stopMotor(); fault("ESTOP"); return false; }
    if (Serial.available() && Serial.peek() == 'S') { Serial.read(); stopMotor(); fault("STOP_CMD"); return false; }
    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    if (millis() - lastMoveT > HOME_STOP_MS) break;                 // stopped: at the hard stop
    if (millis() - t0 > timeoutMs) { stopMotor(); fault("HOME_TIMEOUT"); return false; }
    delay(1);
  }
  drive(0);                                                         // don't keep pushing on the stop
  delay(SETTLE_MS);
  return true;
}

bool homeGuard() {
  state = ST_HOMING;
  homed = false;
  setClipper(false);
  long backoff = lround(HOME_BACKOFF_MM * COUNTS_PER_MM);
  if (HOME_PIN < 0) {
    if (!runToStop(-HOME_STOP_PWM, HOME_TIMEOUT_MS * 2)) return false;          // slow toward the short end
    if (!runUntilHome(HOME_SLOW_PWM, false, backoff, 5000)) return false;       // back off 1 mm
    if (!runToStop(-HOME_STOP_PWM, 5000)) return false;                         // again, for a repeatable stop
  } else {
    if (homePressed() && !runUntilHome(HOME_SLOW_PWM, false, backoff, 5000)) return false;   // already on it: back off
    if (!runUntilHome(-HOME_FAST_PWM, true, 0, HOME_TIMEOUT_MS)) return false;              // fast toward 1/2"
    if (!runUntilHome(HOME_SLOW_PWM, false, backoff, 5000)) return false;                   // back off
    if (!runUntilHome(-HOME_SLOW_PWM, true, 0, 5000)) return false;                         // slow, repeatable click
  }
  writeCount(lround(HOME_MM * COUNTS_PER_MM));
  homed = true;
  driveOk = true;
  state = ST_READY;
  targetMm = GUARD_MIN;              // step off the switch
  arrived = false;
  lastEncMoveMs = millis();
  Serial.println(F("HOMED"));
  Serial.println(F("DONE"));
  return true;
}

// ---------------------------------------------------------------- Guard position loop (non-blocking)
// Same control as the bench test's moveToMm(), but one step per loop() so the sensors, clipper and
// status keep running while the guard moves.
void driveGuard() {
  if (!homed || state == ST_HOMING) return;
  unsigned long now = millis();
  if (now < settleUntil) return;                    // braking after an arrival or a reversal
  float err = targetMm - guardMm();

  if (fabs(err) <= DEADBAND_MM) {
    if (!arrived) { brake(); settleUntil = now + SETTLE_MS; arrived = true; lastSign = 0; }
    else drive(0);                                  // coast: the M4 screw holds the guard without power
    lastEncMoveMs = now;
    return;
  }
  if (state == ST_FAULT) { drive(0); return; }      // in a fault the guard stays where it is

  int sign = err > 0 ? 1 : -1;
  if (lastSign != 0 && sign != lastSign) {          // reversing: brake first to spare the N20 gearbox
    brake(); settleUntil = now + SETTLE_MS; lastSign = 0; lastEncMoveMs = now;
    return;
  }
  if (lastSign == 0) lastEncMoveMs = now;           // starting a move
  lastSign = sign;
  arrived = false;

  if (HOME_PIN >= 0 && sign < 0 && homeRaw()) {   // the switch must never click during a normal move
    fault("HOME_SWITCH");
    writeCount(lround(HOME_MM * COUNTS_PER_MM));
    return;
  }

  drive(sign * constrain((int)(KP * fabs(err)), PWM_MIN, 255));

  long c = readCount();
  if (c != lastEncCount) { lastEncCount = c; lastEncMoveMs = now; }
  else if (now - lastEncMoveMs > STALL_MS) {        // pushing but not moving: jammed, or no 12 V
    driveOk = false;
    fault("GUARD_JAM");
  }
}

// ---------------------------------------------------------------- Sensors
void setupImu() {
  SPI.begin(IMU_SCK, IMU_MISO, IMU_MOSI, IMU_CS);
  imuFound = bno.begin_SPI(IMU_CS, IMU_INT, &SPI);
  if (!imuFound) { Serial.println(F("ERR IMU not found (BNO085 on SPI: check CS 5, INT 14, RST 33, PS0/PS1 for SPI)")); return; }
  bno.enableReport(SH2_GAME_ROTATION_VECTOR, 10000);     // 100 Hz, no compass (the motor magnet can't disturb it)
}

void pollImu() {
  if (!imuFound) return;
  if (bno.wasReset()) bno.enableReport(SH2_GAME_ROTATION_VECTOR, 10000);
  while (bno.getSensorEvent(&sensorValue)) {
    if (sensorValue.sensorId == SH2_GAME_ROTATION_VECTOR) {
      qw = sensorValue.un.gameRotationVector.real;
      qx = sensorValue.un.gameRotationVector.i;
      qy = sensorValue.un.gameRotationVector.j;
      qz = sensorValue.un.gameRotationVector.k;
      lastImuMs = millis();
    }
  }
}

void pollFsr() {
  int b = analogRead(FSR_B_PIN);
  if (USE_THIRD_PAD) { int c = analogRead(FSR_C_PIN); if (c < b) b = c; }
  fsrA = (3 * fsrA + analogRead(FSR_A_PIN)) / 4;
  fsrB = (3 * fsrB + b) / 4;
}

// ---------------------------------------------------------------- Commands
void handleLine(char* line) {
  char* cmd = strtok(line, " ");
  if (!cmd) return;
  char* arg = strtok(NULL, " ");
  switch (cmd[0]) {
    case 'P': break;
    case '?':
      lastStatusMs = 0;
      if (HOME_PIN >= 0) { Serial.print(F("HOME_SENSOR ")); Serial.println(homeRaw() ? F("magnet") : F("no magnet")); }
      break;
    case 'H':
      if (state == ST_FAULT) { Serial.println(F("ERR reset first")); break; }
      homeGuard();
      break;
    case 'G':
      if (!homed || state != ST_READY) break;        // silently ignored: sent 50x per second
      if (arg) {
        float t = clampf(atof(arg), GUARD_MIN, GUARD_MAX);
        if (fabs(t - targetMm) > DEADBAND_MM) { targetMm = t; arrived = false; }
      }
      break;
    case 'C':
      if (arg && arg[0] == '1') {
        if (homed && state == ST_READY) permitUntil = millis() + LEASE_MS;
      } else {
        permitUntil = 0;
        setClipper(false);
      }
      break;
    case 'V':
      setVacuum(arg && arg[0] == '1' && state != ST_FAULT);
      Serial.println(F("OK"));
      break;
    case 'S': fault("STOP_CMD"); break;
    case 'R':
      if (!estopOk()) { Serial.println(F("ERR estop still pressed")); break; }
      estopTripped = false;
      driveOk = true;
      state = homed ? ST_READY : ST_NOT_HOMED;
      Serial.println(F("OK"));
      break;
    default: Serial.println(F("ERR unknown"));
  }
}

void pollSerial() {
  while (Serial.available()) {
    char c = Serial.read();
    lastRxMs = millis();
    if (c == '\r') continue;
    if (c == '\n') { rxBuf[rxLen] = 0; handleLine(rxBuf); rxLen = 0; }
    else if (rxLen < sizeof(rxBuf) - 1) rxBuf[rxLen++] = c;
    else rxLen = 0;
  }
}

void sendStatus() {
  bool permit = millis() < permitUntil;
  uint16_t flags = (homed ? 1 : 0) | (clipperOn ? 2 : 0) | (vacuumOn ? 4 : 0) | (estopOk() ? 8 : 0) |
                   (driveOk ? 16 : 0) | (imuOk() ? 32 : 0) | (triggerHeld() ? 64 : 0) | (permit ? 128 : 0);
  char buf[140];
  snprintf(buf, sizeof(buf), "ST %.4f %.4f %.4f %.4f %d %d %.2f %.2f %u %u",
           qw, qx, qy, qz, fsrA, fsrB, guardMm(), targetMm, state, flags);
  Serial.println(buf);
}

// ---------------------------------------------------------------- Setup / loop
void setup() {
  Serial.begin(115200);
  if (PIN_CLIPPER >= 0) pinMode(PIN_CLIPPER, OUTPUT);
  if (PIN_VACUUM >= 0) pinMode(PIN_VACUUM, OUTPUT);
  if (PIN_OK_LED >= 0) pinMode(PIN_OK_LED, OUTPUT);
  setClipper(false); setVacuum(false);
  pinMode(MOT_IN1_PIN, OUTPUT); pinMode(MOT_IN2_PIN, OUTPUT);
  drive(0);
  pinMode(ENC_A_PIN, INPUT_PULLUP); pinMode(ENC_B_PIN, INPUT_PULLUP);
  if (HOME_PIN >= 0) pinMode(HOME_PIN, HOME_PIN >= 34 ? INPUT : INPUT_PULLUP);   // IO34-39 have no pull-up
  if (PIN_TRIGGER >= 0) pinMode(PIN_TRIGGER, INPUT_PULLUP);
  if (PIN_ESTOP >= 0) pinMode(PIN_ESTOP, INPUT_PULLUP);
  analogReadResolution(12);
  attachInterrupt(digitalPinToInterrupt(ENC_A_PIN), encoderISR, RISING);
  if (PIN_ESTOP >= 0) attachInterrupt(digitalPinToInterrupt(PIN_ESTOP), estopISR, RISING);
  setupImu();
  Serial.println(F("HairBarbot cutter (Maker-ESP32) ready - send H to home the guard"));
}

void loop() {
  pollSerial();
  pollImu();
  if (millis() - lastSensorMs >= 5) { lastSensorMs = millis(); pollFsr(); }   // force pads at 200 Hz

  // 1. E-stop
  if (state != ST_FAULT && (estopTripped || !estopOk())) fault("ESTOP");

  // 2. clipper = trigger held AND both pads pressed AND fresh permit from the laptop AND ready
  bool want = state == ST_READY && triggerHeld() && padsPressed() && millis() < permitUntil &&
              millis() - lastRxMs < HEARTBEAT_MS && (imuOk() || !REQUIRE_IMU);
  if (want != clipperOn) setClipper(want);

  // 3. guard
  driveGuard();

  if (millis() - lastStatusMs >= STATUS_MS) { lastStatusMs = millis(); sendStatus(); }
}
