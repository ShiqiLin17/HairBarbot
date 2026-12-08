// HairBarbot D2.2 guard: bench / test firmware  -- Maker-ESP32 version
// Maker-ESP32 (classic ESP32-WROOM-32) + onboard Motor1 driver
// + Anreak N20 (12 V 1000 rpm, M4 lead-screw shaft, Hall encoder C1/C2) + home switch
// Pins follow the "BarBot Cutter Electronics" schematic (BarBotSchematicV3).
// Ported from the XIAO ESP32-S3 + TB6612FNG version of this sketch.
//
// Arduino IDE: board "ESP32 Dev Module" (esp32 by Espressif).
// The Maker-ESP32 has a USB-serial chip, so Serial works over the Micro USB port as-is.
// Serial Monitor: 115200 baud, line ending "Newline".
//
// POWER: the motor driver runs from the DC jack (6-16 V). Use a 12 V supply for the
// 12 V N20. With USB only, the ESP32 runs but the motor will not turn.
//
// Positions are GUARD LENGTH in mm. Upper limit 25 mm, no lower limit (see GUARD_MAX_MM / USE_MIN_LIMIT).
//
//   H              set home HERE, no movement: current length = HOME_MM (H X12.7 = use 12.7)
//   G28            home with the switch: run toward 1/2" until it clicks, set length = HOME_MM
//   G1 X25.4       go to 25.4 mm (1")          G1 X25.4 S50  same at 50% max speed
//   G91 / G90      relative / absolute moves   G92 X12.7     "the guard is 12.7 mm now"
//   M114           position report             M119          home switch, encoder, force sensors
//   M100 S60 P1000 TEST: raw run at 60% for 1000 ms (negative S = shorter), ignores limits
//   M92 X<counts per mm>   set calibration until reboot
//   M200 A15 B25 T60 S80   back and forth between 15 and 25 mm for 60 s at 80% (any key stops)
//   STOP (or M0)   stop the motor. While anything is moving, sending ANY line stops it at once.
//   R S60 P1000    jog BACKWARD (shorter) at 60% for 1000 ms. Open loop: no encoder needed,
//   F S60 P1000    jog FORWARD (longer).                       ignores limits, any key stops.
//   R X15          move BACKWARD exactly 15 mm (F X15 = forward). Uses the encoder, needs home
//                  set, stays at or below 25 mm (no lower limit while USE_MIN_LIMIT = false). Optional S<1-100> speed.
//   HELP

#include <functional>
#include "soc/gpio_reg.h"   // fast GPIO read inside the encoder interrupt

#if !defined(CONFIG_IDF_TARGET_ESP32)
#error "Wrong board: select Tools > Board > esp32 > ESP32 Dev Module (this version is for the Maker-ESP32)"
#endif

// ---------- Pins (Maker-ESP32, from the BarBot schematic) ----------
// Motor: the guard motor's M1/M2 wires go to the board's Motor1 output (JST or top two
// screw terminals). The onboard driver for Motor1 is controlled by IO13 and IO27
// (schematic nets MOT1/MOT2 on IO_13/M0 and IO_27/M0). Two-input control, like the
// TB6612's AIN1/AIN2: PWM on one input = run, both HIGH = brake, both LOW = coast.
const int MOT_IN1_PIN = 13;   // Motor1 driver input 1 (net MOT1)
const int MOT_IN2_PIN = 27;   // Motor1 driver input 2 (net MOT2)

// Encoder: powered from 3.3V (left header) and GND. Both channels are used now.
const int ENC_A_PIN = 26;     // IO26 S pin <- encoder C1 (net ENCA)
const int ENC_B_PIN = 25;     // IO25 S pin <- encoder C2 (net ENCB)

// Home switch: NOT in the schematic. IO32 is free on the IO header and has an internal
// pull-up. Wire COM -> IO32 S pin, NO -> any G pin. Pressed = LOW.
// (Avoid IO12, IO2 and IO15: they are boot strapping pins.)
const int HOME_PIN = 32;

// Force sensors: schematic nets TOUCH1 (IO36) and TOUCH2 (IO39). Input-only ADC1 pins,
// no internal pull-ups, which is fine for analog reads. TOUCH3 (IO34) is not used here.
const int FSR_TL_PIN = 36;    // force sensor top-left  (TOUCH1)
const int FSR_BR_PIN = 39;    // force sensor bottom-right (TOUCH2)

// BNO085 IMU on SPI (SCK 18, MISO 19, MOSI 23, CS 5, INT 14, RST 33) is not used here.
// IO14 doubles as a Motor3 pin: set the board's "Motor and IO Switch" to IO for M3.

static_assert(ENC_B_PIN < 32, "ENC_B_PIN must be GPIO0-31 for the fast register read");

// ---------- Mechanics (guide: "MEASURE" values, set on the bench) ----------
const float LEAD_MM    = 0.7;    // M4 thread. Check: 10 screw turns = 7.0 mm
const float GEAR_RATIO = 100.0;  // MEASURE (a 12 V 1000 rpm N20 is often nearer 1:30)
const float ENC_PPR    = 7.0;    // MEASURE: rising edges on C1 per motor-shaft turn
float countsPerMm = ENC_PPR * GEAR_RATIO / LEAD_MM;   // counted on C1 rising edges

const float HOME_MM    = 12.2;   // MEASURE: guard length when the switch clicks
const float GUARD_MIN_MM = 12.7; // 1/2" (only enforced if USE_MIN_LIMIT is true)
const bool  USE_MIN_LIMIT = false; // false = no lower limit, the guard can go below 12.7 mm
const float GUARD_MAX_MM = 25.0; // upper limit (was 44.45 = 1-3/4")
const bool  MOTOR_REVERSED = true; // set true if a "longer" command makes the guard shorter
const bool  ENC_REVERSED   = false; // set true if M100 S60 reports negative counts

// ---------- Control (guide: proportional, KP 120 PWM/mm, deadband 0.05 mm) ----------
const int   PWM_MIN     = 90;    // MEASURE again: the onboard driver differs from the TB6612
const float KP          = 120.0; // PWM per mm of error
const float DEADBAND_MM = 0.05;
const float ON_TARGET_MM = 1.0;  // the guide's "on target" window, reported in M114
const unsigned long STALL_MS  = 500;
const unsigned long SETTLE_MS = 40;
const int   MAX_CORRECTIONS = 5;

// ---------- Homing ----------
const int   HOME_FAST_PWM  = 200;
const int   HOME_SLOW_PWM  = PWM_MIN + 20;
const float HOME_BACKOFF_MM = 1.0;
const unsigned long HOME_TIMEOUT_MS = 15000;  // full stroke is ~5.5 s at full speed

// ---------- Encoder: quadrature, direction read from channel B ----------
// On each rising edge of C1 the level of C2 tells which way the shaft turned, so the
// count stays right even if the guard is pushed by hand or coasts after a reversal.
// Counting stays at 1x (C1 rising edges) so ENC_PPR keeps the same meaning as before.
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

long readCount() {
  portENTER_CRITICAL(&encMux);
  long c = encCount;
  portEXIT_CRITICAL(&encMux);
  return c;
}

void writeCount(long c) {
  portENTER_CRITICAL(&encMux);
  encCount = c;
  portEXIT_CRITICAL(&encMux);
}

float currentMm() { return readCount() / countsPerMm; }

// ---------- Motor ----------
bool  homed        = false;
bool  relativeMode = false;
float speedPct     = 100.0;
int   lastSign     = 0;

// pwm: -255 (shorter, full) .. 0 (coast) .. +255 (longer, full)
void drive(int pwm) {
  pwm = constrain(pwm, -255, 255);
  int p = MOTOR_REVERSED ? -pwm : pwm;
  if (p > 0)      { analogWrite(MOT_IN1_PIN, p);  analogWrite(MOT_IN2_PIN, 0);  }
  else if (p < 0) { analogWrite(MOT_IN1_PIN, 0);  analogWrite(MOT_IN2_PIN, -p); }
  else            { analogWrite(MOT_IN1_PIN, 0);  analogWrite(MOT_IN2_PIN, 0);  }  // coast
}

void brake() {   // both inputs HIGH = short brake
  analogWrite(MOT_IN1_PIN, 255);
  analogWrite(MOT_IN2_PIN, 255);
}

void stopMotor() { brake(); delay(SETTLE_MS); drive(0); }

// True if anything arrived over Serial (the user wants to stop). Clears the input.
bool stopRequested() {
  if (!Serial.available()) return false;
  delay(5);                                   // let the rest of the line arrive
  while (Serial.available()) Serial.read();
  return true;
}

// Wait ms milliseconds, but stop the motor early if the user sends anything.
// Returns true if stopped by the user.
bool waitOrStop(unsigned long ms) {
  unsigned long t0 = millis();
  while (millis() - t0 < ms) {
    if (stopRequested()) { stopMotor(); Serial.println("STOPPED by user."); return true; }
    delay(1);
  }
  return false;
}

bool homePressed() {   // two reads 1 ms apart, both LOW
  if (digitalRead(HOME_PIN) != LOW) return false;
  delay(1);
  return digitalRead(HOME_PIN) == LOW;
}

// Run at a fixed PWM until done() is true. Returns false on stall or timeout.
bool runUntil(int pwm, std::function<bool()> done, unsigned long timeoutMs) {
  unsigned long t0 = millis(), lastMoveT = millis();
  long lastC = readCount();
  drive(pwm);
  while (!done()) {
    if (stopRequested()) { stopMotor(); Serial.println("STOPPED by user."); return false; }
    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    if (millis() - lastMoveT > STALL_MS) { stopMotor(); Serial.println("ERROR stalled (no encoder counts)"); return false; }
    if (millis() - t0 > timeoutMs)       { stopMotor(); Serial.println("ERROR timeout"); return false; }
    delay(1);
  }
  stopMotor();
  return true;
}

bool homeGuard() {
  Serial.println("Homing...");
  // Already on the switch: back off first
  if (homePressed()) {
    long start = readCount();
    long need  = lround(HOME_BACKOFF_MM * countsPerMm);
    if (!runUntil(HOME_SLOW_PWM, [&]{ return readCount() - start >= need && !homePressed(); }, 5000)) return false;
  }
  // Fast approach toward 1/2"
  if (!runUntil(-HOME_FAST_PWM, []{ return homePressed(); }, HOME_TIMEOUT_MS)) return false;
  // Back off, then slow approach for a repeatable click point
  writeCount(lround(HOME_MM * countsPerMm));
  long start = readCount();
  long need  = lround(HOME_BACKOFF_MM * countsPerMm);
  if (!runUntil(HOME_SLOW_PWM, [&]{ return readCount() - start >= need; }, 5000)) return false;
  if (!runUntil(-HOME_SLOW_PWM, []{ return homePressed(); }, 5000)) return false;
  writeCount(lround(HOME_MM * countsPerMm));
  homed = true;
  lastSign = 0;
  Serial.println("HOMED");
  return true;
}

// Closed-loop move to a guard length in mm. speed = 1..100 (% of max PWM).
// Call from your own code, e.g. moveToMm(25.4, 100).
bool moveToMm(float targetMm, float speed) {
  if (!homed) { Serial.println("Refused: not homed. Send H to set home here (or G28 to home with the switch)."); return false; }
  if ((USE_MIN_LIMIT && targetMm < GUARD_MIN_MM) || targetMm > GUARD_MAX_MM) {
    if (USE_MIN_LIMIT) Serial.printf("Refused: %.2f mm is outside %.2f to %.2f mm\n", targetMm, GUARD_MIN_MM, GUARD_MAX_MM);
    else               Serial.printf("Refused: %.2f mm is above the %.2f mm maximum\n", targetMm, GUARD_MAX_MM);
    return false;
  }
  int maxPwm = PWM_MIN + (int)((255 - PWM_MIN) * constrain(speed, 1.0f, 100.0f) / 100.0f);
  long lastC = readCount();
  unsigned long lastMoveT = millis();
  int corrections = 0;

  while (true) {
    if (stopRequested()) { stopMotor(); Serial.println("STOPPED by user."); return false; }
    float err = targetMm - currentMm();

    if (fabs(err) <= DEADBAND_MM) {                 // arrived: brake, settle, re-check
      brake();
      delay(SETTLE_MS);
      lastSign = 0;
      if (fabs(targetMm - currentMm()) <= DEADBAND_MM || ++corrections > MAX_CORRECTIONS) break;
      lastMoveT = millis();
      continue;
    }

    int sign = err > 0 ? 1 : -1;
    if (lastSign != 0 && sign != lastSign) {        // reversing: brake first to spare the
      brake(); delay(SETTLE_MS);                    // N20 gearbox (the quadrature encoder
      lastMoveT = millis();                         // keeps counting correctly either way)
    }
    lastSign = sign;

    // Safety: the home switch should never click during a normal move
    if (sign < 0 && homePressed()) {
      stopMotor();
      writeCount(lround(HOME_MM * countsPerMm));
      Serial.println("STOPPED: home switch hit during move; position reset to HOME_MM. Re-home or check calibration.");
      return false;
    }

    int pwm = constrain((int)(KP * fabs(err)), PWM_MIN, maxPwm);
    drive(sign * pwm);

    long c = readCount();
    if (c != lastC) { lastC = c; lastMoveT = millis(); }
    else if (millis() - lastMoveT > STALL_MS) {
      stopMotor();
      Serial.println("STOPPED: stalled (no encoder counts). Check wiring/binding, 12 V supply, or raise PWM_MIN.");
      return false;
    }
    delay(1);
  }
  drive(0);   // coast; the M4 screw holds the guard without power
  return true;
}

bool moveByMm(float d, float speed) { return moveToMm(currentMm() + d, speed); }

// ---------- Commands ----------
bool getParam(const String &cmd, char letter, float &value) {
  int i = cmd.indexOf(letter);
  if (i < 0) return false;
  value = cmd.substring(i + 1).toFloat();
  return true;
}

void printPosition() {
  Serial.printf("GUARD %.3f mm (%.3f in)  counts:%ld  homed:%s  mode:%s  S:%.0f%%\n",
                currentMm(), currentMm() / 25.4, readCount(), homed ? "yes" : "NO",
                relativeMode ? "relative" : "absolute", speedPct);
}

void printSensors() {
  Serial.printf("home switch:%s  encoder C1:%d C2:%d  FSR top-left:%d  FSR bottom-right:%d  (raw, 0-4095)\n",
                digitalRead(HOME_PIN) == LOW ? "PRESSED" : "open",
                digitalRead(ENC_A_PIN), digitalRead(ENC_B_PIN),
                analogRead(FSR_TL_PIN), analogRead(FSR_BR_PIN));
}

void printHelp() {
  Serial.println("Commands: H [X<mm>] set home here (no move) | G28 home with switch");
  Serial.println("          G1 X<mm> [S<1-100>] | G90 abs | G91 rel | G92 X<mm> set");
  Serial.println("          M114 position | M119 sensors | M100 S<+-%> P<ms> test | M92 X<counts/mm> | HELP");
  Serial.println("          M200 A<mm> B<mm> T<seconds> [S<1-100>] back-and-forth test");
  Serial.println("          STOP or M0 stop | R [S<%>] [P<ms>] jog backward (shorter) | F [S<%>] [P<ms>] jog forward");
  Serial.println("          R X<mm> [S<1-100>] move back by mm | F X<mm> [S<1-100>] move forward by mm (encoder)");
  Serial.println("          While moving, sending anything stops the motor.");
  Serial.printf("Config: %.1f counts/mm, max %.2f mm, min %s, home %.2f mm, PWM_MIN %d, KP %.0f\n",
                countsPerMm, GUARD_MAX_MM, USE_MIN_LIMIT ? "12.70 mm" : "none", HOME_MM, PWM_MIN, KP);
}

void testRun(float pct, float ms) {
  long before = readCount();
  int pwm = (int)(constrain(pct, -100.0f, 100.0f) * 2.55f);
  Serial.printf("Test: PWM %d for %.0f ms (%s)...\n", pwm, ms, pwm >= 0 ? "longer" : "shorter");
  drive(pwm);
  if (!waitOrStop((unsigned long)ms)) stopMotor();
  long moved = readCount() - before;
  Serial.printf("Encoder: %ld counts (= %.3f mm at current calibration)\n", moved, moved / countsPerMm);
  if (moved == 0)
    Serial.println("No counts: check encoder 3.3V/GND, C1->IO26, C2->IO25, and the 12 V supply.");
  else if ((pwm > 0 && moved < 0) || (pwm < 0 && moved > 0))
    Serial.println("Count direction is opposite to the command: set ENC_REVERSED = true.");
  Serial.println("counts/mm = |counts| / measured mm  ->  M92 X<value>");
}

// Open-loop jog: run at pct % (positive = longer, negative = shorter) for ms milliseconds.
// Works without the encoder and ignores the length limits; sending anything stops it.
void jog(float pct, float ms) {
  pct = constrain(pct, -100.0f, 100.0f);
  int pwm = (int)(pct * 2.55f);
  long before = readCount();
  Serial.printf("Jog %s at %.0f%% for %.0f ms (send anything to stop)...\n",
                pwm >= 0 ? "FORWARD (longer)" : "BACKWARD (shorter)", fabs(pct), ms);
  drive(pwm);
  if (!waitOrStop((unsigned long)ms)) stopMotor();
  Serial.printf("ok  jog done, encoder moved %ld counts.  ", readCount() - before);
  printPosition();
}

// Back-and-forth test: move between lengths a and b until 'seconds' have passed.
// Sending anything over Serial stops it immediately.
void cycleTest(float a, float b, float seconds, float speed) {
  if (!homed) { Serial.println("Refused: not homed. Send H first."); return; }
  if (a > GUARD_MAX_MM || b > GUARD_MAX_MM ||
      (USE_MIN_LIMIT && (a < GUARD_MIN_MM || b < GUARD_MIN_MM))) {
    Serial.printf("Refused: A and B must be at most %.2f mm%s\n", GUARD_MAX_MM,
                  USE_MIN_LIMIT ? " and at least 12.70 mm" : "");
    return;
  }
  Serial.printf("Cycling %.2f <-> %.2f mm for %.0f s at %.0f%% speed. Send any key to stop.\n",
                a, b, seconds, speed);
  unsigned long t0 = millis();
  unsigned long durMs = (unsigned long)(seconds * 1000.0f);
  int cycles = 0;
  bool ok = true;
  while (millis() - t0 < durMs) {
    if (stopRequested()) { Serial.println("Stopped by user."); break; }
    if (!(ok = moveToMm(a, speed))) break;
    if (stopRequested()) { Serial.println("Stopped by user."); break; }
    if (!(ok = moveToMm(b, speed))) break;
    cycles++;
    if (cycles % 5 == 0) Serial.printf("  %d cycles, %.0f s\n", cycles, (millis() - t0) / 1000.0f);
  }
  Serial.printf("%s  %d full cycles in %.1f s.  ", ok ? "Done." : "Aborted (see error above).",
                cycles, (millis() - t0) / 1000.0f);
  printPosition();
}

void handleCommand(String cmd) {
  cmd.trim();
  cmd.toUpperCase();
  if (cmd.length() == 0) return;

  float x, s, p;
  if (cmd.startsWith("HELP")) printHelp();
  else if (cmd == "STOP" || cmd == "M0") {
    stopMotor();
    Serial.println("ok  motor stopped");
  }
  else if ((cmd.startsWith("R") || cmd.startsWith("F")) && getParam(cmd, 'X', x)) {
    // Measured move by distance: R X15 = 15 mm shorter, F X15 = 15 mm longer (uses the encoder)
    float d = fabs(x), sp = speedPct;
    if (getParam(cmd, 'S', sp)) sp = constrain(sp, 1.0f, 100.0f);
    bool back = cmd.startsWith("R");
    Serial.printf("Moving %s %.2f mm...\n", back ? "BACKWARD (shorter)" : "FORWARD (longer)", d);
    if (moveByMm(back ? -d : d, sp)) { Serial.print("ok  "); printPosition(); }
  }
  else if (cmd.startsWith("R") || cmd.startsWith("F")) {   // open-loop timed jog
    float js = 60, jp = 1000;
    getParam(cmd, 'S', js);
    getParam(cmd, 'P', jp);
    js = fabs(js);
    jog(cmd.startsWith("R") ? -js : js, jp);
  }
  else if (cmd.startsWith("H")) {               // set home HERE, no movement
    if (!getParam(cmd, 'X', x)) x = HOME_MM;
    writeCount(lround(x * countsPerMm));
    homed = true;
    lastSign = 0;
    Serial.printf("ok  home set here (no movement): guard = %.2f mm\n", x);
    printPosition();
  }
  else if (cmd.startsWith("G28")) {             // home by running to the switch
    if (homeGuard()) printPosition();
  }
  else if (cmd.startsWith("G0") || cmd.startsWith("G1")) {
    if (getParam(cmd, 'S', s)) speedPct = constrain(s, 1.0f, 100.0f);
    if (!getParam(cmd, 'X', x)) { Serial.println("Need an X value, e.g. G1 X25.4"); return; }
    bool ok = relativeMode ? moveByMm(x, speedPct) : moveToMm(x, speedPct);
    if (ok) { Serial.print("ok  "); printPosition(); }
  }
  else if (cmd.startsWith("G90")) { relativeMode = false; Serial.println("ok  absolute mode"); }
  else if (cmd.startsWith("G91")) { relativeMode = true;  Serial.println("ok  relative mode"); }
  else if (cmd.startsWith("G92")) {
    if (!getParam(cmd, 'X', x)) x = HOME_MM;
    writeCount(lround(x * countsPerMm));
    homed = true;
    Serial.print("ok  "); printPosition();
  }
  else if (cmd.startsWith("M200")) {
    float a = 20.0, b = 25.0, t = 10.0, sp = speedPct;
    getParam(cmd, 'A', a);
    getParam(cmd, 'B', b);
    getParam(cmd, 'T', t);
    if (getParam(cmd, 'S', sp)) sp = constrain(sp, 1.0f, 100.0f);
    cycleTest(a, b, t, sp);
  }
  else if (cmd.startsWith("M114")) printPosition();
  else if (cmd.startsWith("M119")) printSensors();
  else if (cmd.startsWith("M100")) {
    if (!getParam(cmd, 'S', s)) s = 50;
    if (!getParam(cmd, 'P', p)) p = 1000;
    testRun(s, p);
  }
  else if (cmd.startsWith("M92")) {
    if (getParam(cmd, 'X', x) && x > 0) {
      float mm = currentMm();
      countsPerMm = x;
      writeCount(lround(mm * countsPerMm));
      Serial.printf("ok  %.2f counts/mm (copy into the code to keep it)\n", countsPerMm);
    } else Serial.println("Usage: M92 X<counts per mm>");
  }
  else Serial.println("Unknown command. Type HELP");
}

void setup() {
  Serial.begin(115200);
  pinMode(MOT_IN1_PIN, OUTPUT);
  pinMode(MOT_IN2_PIN, OUTPUT);
  drive(0);
  pinMode(ENC_A_PIN, INPUT_PULLUP);
  pinMode(ENC_B_PIN, INPUT_PULLUP);
  pinMode(HOME_PIN, INPUT_PULLUP);
  analogReadResolution(12);
  attachInterrupt(digitalPinToInterrupt(ENC_A_PIN), encoderISR, RISING);
  delay(500);
  Serial.println("HairBarbot D2.2 guard test (Maker-ESP32) ready. Not homed: send H.");
  printHelp();
}

void loop() {
  if (Serial.available()) {
    String line = Serial.readStringUntil('\n');
    handleCommand(line);
  }
}