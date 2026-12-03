/*
  HairBarbot handheld - firmware for the Rev 3 cutter board (Maker-ESP32)
  ========================================================================
  Two small ROLLERS on a carriage touch the scalp. A DC motor with an encoder moves that carriage,
  which sets how far the blade is from the scalp = how long the hair is left (3..60 mm).

  This board (schematic: "BarBot Cutter Electronics" Rev 3):
    - drives the roller motor (DC, on the board's motor driver) and holds it at a length using its encoder
    - reads a BNO08x orientation sensor over SPI (which way the cutter points / is tilted)
    - reads three force sensors (FSR1..3), reported as raw numbers for now
    - talks over USB serial AND Bluetooth (same commands on both)
  Rev 3 has no E-stop, no trigger, no clipper or vacuum relay, and no rolled-distance encoder.
  The Hall sensor (GPIO 35) isn't connected yet, so homing is manual (see H below).
  The older stepper/BNO055 version of this file is in the git history.

  Libraries (Arduino Library Manager): NimBLE-Arduino (2.x), ESP32Encoder, Adafruit BNO08x
  (+ Adafruit BusIO, Adafruit Unified Sensor). Board: "ESP32 Dev Module".
  Build + flash from the terminal (this board's USB chip needs the slower upload speed):
    arduino-cli compile --fqbn esp32:esp32:esp32 .
    arduino-cli upload  --fqbn esp32:esp32:esp32:UploadSpeed=115200 -p <port> .

  Commands: one per line, 115200 baud on USB, or written over Bluetooth
    H            start homing: the rollers drive out ~3 mm, then jog them with J
    J <mm>       jog by this much while homing (+ = longer / out, - = shorter / in), max 10 mm per command
    H 1          "the rollers are at their shortest now": that spot becomes 3 mm, board is READY
    H 0          cancel homing
    G <mm>       roller target length, 3..60 mm (ignored unless READY)
    D <pwr> <ms> motor test: drive at pwr % (-100..100, + = out) for up to 500 ms. Not in FAULT.
    K <counts>   set encoder counts per mm of roller travel (saved on the board). K alone prints it.
    I            retry starting the orientation sensor (motor must be stopped)
    S            stop now: motor off, FAULT
    R            reset fault
    ?            print one status line now
    P            heartbeat (does nothing)
  Board -> PC/phone
    ST qw qx qy qz rolled guard target state flags        (50 Hz, same layout as before)
       qw..qz = orientation quaternion (BNO08x rotation vector)
       rolled = always 0 (no rolled-distance encoder on Rev 3)
       guard  = roller length now, mm (before homing: mm moved since power-up)
       state  : 0 NOT_HOMED, 1 HOMING, 2 READY, 4 FAULT
       flags  : 1 homed, 32 IMU OK, 256 phone connected, 512 motor powered
                (2 clipper, 4 vacuum, 8 E-stop OK, 16 roller encoder, 64 trigger, 128 permit: always 0)
    EX counts pwm fsr1 fsr2 fsr3                         (10 Hz)
       counts = motor encoder count, pwm = motor power % now, fsr = raw 0..4095
    OK | DONE | HOMED | ERR <text> | FAULT <reason>

  Bluetooth (Bluetooth Low Energy, "Nordic UART Service" layout, so phone apps like nRF Connect work):
    name    HairBarbot-XXXX (last 4 hex digits of the chip's Bluetooth address, printed on USB at startup)
    service 6E400001-B5A3-F393-E0A9-E50E24DCCA9E
    RX      6E400002-...  phone -> board: the command lines above. One or more lines per write;
                          the last line may leave out the newline.
    TX      6E400003-...  board -> phone: notify, the same lines as USB, each ending in \n
                          (long lines are split across notifications; join them at \n).
    One phone at a time. No pairing yet (prototype). USB and Bluetooth both work; STOP from either wins.

  SAFETY IN THIS FILE
    1. STOP (S) turns the motor off at once, from USB or Bluetooth.
    2. Motion guards, checked every 0.3 s while the motor is powered:
         encoder barely moves                    -> motor off, FAULT STALL
         encoder moves opposite to the power     -> motor off, FAULT WRONG_WAY (encoder/motor direction
                                                    mismatch: without this the controller runs away)
         powered 5 s without reaching the target -> motor off, FAULT MOVE_TIMEOUT
    3. Lengths are clamped to 3..60 mm and refused until homed. Jogs are max 10 mm each.
    4. The motor never moves on its own at power-up.
*/

#include <SPI.h>
#include <Preferences.h>
#include <ESP32Encoder.h>
#include <Adafruit_BNO08x.h>
#include <NimBLEDevice.h>
#include <esp_mac.h>

// ---------------------------------------------------------------- Pins (Rev 3 schematic)
const uint8_t PIN_MOT1 = 13, PIN_MOT2 = 27;   // motor channel M0 (DIP switch on "Motor")
const uint8_t PIN_M1A = 4, PIN_M1B = 2;       // motor channel M1: unused, held off
const uint8_t PIN_ENCA = 26, PIN_ENCB = 25;   // motor encoder
const uint8_t PIN_IMU_CS = 5, PIN_IMU_INT = 14, PIN_IMU_RST = 33;   // BNO08x SPI (SCK 18, MISO 19, MOSI 23)
const uint8_t PIN_HALL = 35;                  // A1104 Hall switch (not connected yet, unused)
const uint8_t PIN_FSR[3] = {36, 39, 34};      // force sensors TOUCH1..3 (analog)

// ---------------------------------------------------------------- Tunables
const float GUARD_MIN = 3.0, GUARD_MAX = 60.0;
const float HOME_BACKOFF_MM = 3.0;     // how far H drives out before you jog in
const float JOG_MAX_MM = 10.0;
const int   MOTOR_DIR = 1;             // flip to -1 if positive power moves the rollers IN
const int   ENC_DIR = -1;              // flip if moving OUT makes the count go down. -1: measured 2026-12-03
                                       // (+ power moved the rollers out while the raw count went down)
const float DEFAULT_COUNTS_PER_MM = 100.0;   // placeholder until measured: set with "K <counts>"
const float KP = 40.0;                 // motor power % per mm of error
const float PWM_MIN = 25.0;            // least power that still moves the carriage (tune)
const float PWM_MAX = 80.0;
const float DEADBAND_MM = 0.05;        // close enough: motor off
const unsigned long STALL_MS = 300;    // motion is checked over windows this long while powered:
const long  STALL_COUNTS = 3;          //   moved less than this = stalled; moved more than this the
                                       //   wrong way = encoder backwards
const unsigned long MOVE_TIMEOUT_MS = 5000;   // powered this long without reaching the target = fault
const uint32_t PWM_FREQ = 20000;
const uint8_t PWM_BITS = 8;
const unsigned long STATUS_MS = 20, EXTRA_MS = 100, CONTROL_MS = 5;

// ---------------------------------------------------------------- Objects / state
ESP32Encoder encoder;
Adafruit_BNO08x bno(PIN_IMU_RST);
Preferences prefs;

enum { ST_NOT_HOMED = 0, ST_HOMING = 1, ST_READY = 2, ST_FAULT = 4 };
uint8_t state = ST_NOT_HOMED;
bool homed = false, imuStarted = false;
float countsPerMm = DEFAULT_COUNTS_PER_MM;
float offsetMm = 0;                    // length = counts / countsPerMm + offsetMm
float targetMm = 0;
bool tracking = false;                 // true: the controller holds targetMm
float pwmNow = 0;                      // motor power %, + = out
unsigned long testUntil = 0;           // motor test (D) running until this time
unsigned long lastStatusMs = 0, lastExtraMs = 0, lastControlMs = 0, lastImuMs = 0;
unsigned long windowStartMs = 0;       // motion guard window (see controlMotor)
long windowCounts = 0;
int windowSign = 0;                    // sign of the motor power during this window
unsigned long poweredSinceMs = 0;      // when the motor last went from off to powered
float qw = 1, qx = 0, qy = 0, qz = 0;
const size_t CMD_LEN = 64;
char rxBuf[CMD_LEN];
uint8_t rxLen = 0;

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
char bleName[20];

// ---------------------------------------------------------------- Helpers
long counts() { return ENC_DIR * (long)encoder.getCount(); }
float lengthMm() { return counts() / countsPerMm + offsetMm; }
float clampf(float v, float lo, float hi) { return v < lo ? lo : (v > hi ? hi : v); }
bool imuOk() { return imuStarted && millis() - lastImuMs < 200; }

// Send one line to the phone (if connected), split to fit the link's packet size.
void bleSend(const char* line) {
  if (!bleConnected || !bleTx) return;
  char buf[160];
  int n = snprintf(buf, sizeof(buf), "%s\n", line);
  if (n <= 0) return;
  if (n > (int)sizeof(buf) - 1) n = sizeof(buf) - 1;
  int chunk = (int)bleServer->getPeerMTU(bleConnHandle) - 3;
  if (chunk < 20) chunk = 20;
  for (int i = 0; i < n; i += chunk) {
    int len = (n - i < chunk) ? n - i : chunk;
    bleTx->notify((const uint8_t*)buf + i, len);
  }
}

// One line out, to USB and the phone.
void reply(const char* line) {
  Serial.println(line);
  bleSend(line);
}

// ---------------------------------------------------------------- Motor
// power in %, + = rollers out (longer). 0 = off (both inputs low = coast).
void setMotor(float power) {
  power = clampf(power, -100, 100);
  pwmNow = power;
  float p = power * MOTOR_DIR;
  uint32_t duty = (uint32_t)(fabsf(p) / 100.0f * ((1 << PWM_BITS) - 1) + 0.5f);
  if (p > 0)      { ledcWrite(PIN_MOT1, duty); ledcWrite(PIN_MOT2, 0); }
  else if (p < 0) { ledcWrite(PIN_MOT1, 0);    ledcWrite(PIN_MOT2, duty); }
  else            { ledcWrite(PIN_MOT1, 0);    ledcWrite(PIN_MOT2, 0); }
}

void motorOff() {
  tracking = false;
  testUntil = 0;
  setMotor(0);
}

void fault(const char* why) {
  motorOff();
  if (state != ST_FAULT) {
    state = ST_FAULT;
    char buf[48];
    snprintf(buf, sizeof(buf), "FAULT %s", why);
    reply(buf);
  }
}

// Runs every CONTROL_MS: motor test, position hold, stall guard.
void controlMotor() {
  unsigned long now = millis();
  if (testUntil) {
    if ((long)(now - testUntil) >= 0) {        // test over: stop, and hold here from now on
      testUntil = 0;
      setMotor(0);
      targetMm = lengthMm();
      tracking = (state == ST_READY || state == ST_HOMING);
    }
  } else if (tracking) {
    float err = targetMm - lengthMm();
    if (fabsf(err) < DEADBAND_MM) setMotor(0);
    else {
      float p = clampf(KP * err, -PWM_MAX, PWM_MAX);
      if (fabsf(p) < PWM_MIN) p = p > 0 ? PWM_MIN : -PWM_MIN;
      setMotor(p);
    }
  } else {
    setMotor(0);
  }

  // motion guards: every STALL_MS of power in one direction, the encoder must have moved
  // that same way. A new window starts whenever the power changes direction or stops,
  // so the motor coasting on after a reversal doesn't count.
  long c = counts();
  int sign = pwmNow > 0 ? 1 : (pwmNow < 0 ? -1 : 0);
  if (sign == 0) poweredSinceMs = now;
  if (sign != windowSign) {
    windowSign = sign;
    windowStartMs = now;
    windowCounts = c;
  } else if (sign != 0 && now - windowStartMs >= STALL_MS) {
    long moved = (c - windowCounts) * sign;      // + = the way the power pushes
    if (moved < -STALL_COUNTS) { fault("WRONG_WAY"); return; }
    if (moved < STALL_COUNTS) { fault("STALL"); return; }
    windowStartMs = now;
    windowCounts = c;
  }
  if (sign != 0 && now - poweredSinceMs > MOVE_TIMEOUT_MS) fault("MOVE_TIMEOUT");
}

// ---------------------------------------------------------------- Orientation sensor (BNO08x, SPI)
// Blocks for up to ~1 s if the sensor doesn't answer, so only call it with the motor off.
void startImu() {
  imuStarted = bno.begin_SPI(PIN_IMU_CS, PIN_IMU_INT);
  if (imuStarted) imuStarted = bno.enableReport(SH2_ROTATION_VECTOR, 10000);   // 100 Hz
  if (imuStarted) { reply("OK IMU started"); return; }
  // INT is pulled up here; the sensor pulls it low when it has data. Always high = no answer
  // (no power, a loose wire, or not in SPI mode); low = it's there but SPI isn't working.
  char buf[96];
  snprintf(buf, sizeof(buf), "ERR IMU not found (INT pin %s). Check power/wiring, then send I to retry",
           digitalRead(PIN_IMU_INT) ? "stays high" : "is low");
  reply(buf);
}

void pollImu() {
  if (!imuStarted) return;
  if (bno.wasReset()) bno.enableReport(SH2_ROTATION_VECTOR, 10000);
  sh2_SensorValue_t v;
  if (bno.getSensorEvent(&v) && v.sensorId == SH2_ROTATION_VECTOR) {
    qw = v.un.rotationVector.real;
    qx = v.un.rotationVector.i;
    qy = v.un.rotationVector.j;
    qz = v.un.rotationVector.k;
    lastImuMs = millis();
  }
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
      if (line[0] == 'S') bleStopRequested = true;              // STOP skips the queue
      else xQueueSend(bleQueue, line, 0);                      // full queue: drop
      len = 0;
    }
  }
};

void setupBluetooth() {
  bleQueue = xQueueCreate(16, CMD_LEN);
  uint8_t mac[6];
  esp_read_mac(mac, ESP_MAC_BT);
  snprintf(bleName, sizeof(bleName), "HairBarbot-%02X%02X", mac[4], mac[5]);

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

  char buf[48];
  snprintf(buf, sizeof(buf), "Bluetooth name: %s", bleName);
  reply(buf);
}

// ---------------------------------------------------------------- Commands (USB and Bluetooth)
void handleLine(char* line) {
  char* cmd = strtok(line, " ");
  if (!cmd) return;
  char* arg = strtok(NULL, " ");
  char* arg2 = strtok(NULL, " ");
  char buf[64];
  switch (cmd[0]) {
    case 'P': break;
    case '?': lastStatusMs = 0; break;
    case 'H':
      if (state == ST_FAULT) { reply("ERR reset first"); break; }
      if (!arg) {                                   // start: drive out a little, then jog
        testUntil = 0;
        homed = false;
        offsetMm = 0;
        offsetMm = -lengthMm();                     // call this spot 0 while homing
        targetMm = HOME_BACKOFF_MM;
        tracking = true;
        state = ST_HOMING;
        reply("OK homing: jog with J until the rollers are at their shortest, then H 1");
      } else if (arg[0] == '1') {                   // confirm: this is the shortest length
        if (state != ST_HOMING) { reply("ERR start homing with H first"); break; }
        offsetMm += GUARD_MIN - lengthMm();
        targetMm = GUARD_MIN;
        tracking = true;
        homed = true;
        state = ST_READY;
        reply("HOMED");
        reply("DONE");
      } else {                                      // H 0: cancel
        motorOff();
        if (state == ST_HOMING) state = ST_NOT_HOMED;
        reply("OK");
      }
      break;
    case 'J':
      if (state != ST_HOMING) { reply("ERR jog only while homing (H)"); break; }
      if (arg) {
        targetMm = lengthMm() + clampf(atof(arg), -JOG_MAX_MM, JOG_MAX_MM);
        tracking = true;
      }
      break;
    case 'G':
      if (!homed || state != ST_READY) break;      // silently ignored: may be sent 50x per second
      if (arg) { targetMm = clampf(atof(arg), GUARD_MIN, GUARD_MAX); tracking = true; }
      break;
    case 'D': {
      if (state == ST_FAULT) { reply("ERR reset first"); break; }
      if (!arg) { reply("ERR D <power -100..100> <ms up to 500>"); break; }
      long ms = arg2 ? atol(arg2) : 200;
      if (ms < 1) ms = 1;
      if (ms > 500) ms = 500;
      tracking = false;
      setMotor(atof(arg));
      testUntil = millis() + ms;
      if (testUntil == 0) testUntil = 1;
      snprintf(buf, sizeof(buf), "OK motor test %.0f%% for %ld ms, counts now %ld", pwmNow, ms, counts());
      reply(buf);
      break;
    }
    case 'K':
      if (arg) {
        float k = atof(arg);
        if (k < 1) { reply("ERR counts per mm must be at least 1"); break; }
        float len = lengthMm();
        countsPerMm = k;
        offsetMm = len - counts() / countsPerMm;   // keep the current length the same
        targetMm = len;
        prefs.putFloat("cpm", countsPerMm);
      }
      snprintf(buf, sizeof(buf), "OK counts per mm = %.2f", countsPerMm);
      reply(buf);
      break;
    case 'I':
      if (pwmNow != 0 || tracking || testUntil) { reply("ERR stop the motor first (S)"); break; }
      startImu();
      break;
    case 'S': fault("STOP_CMD"); break;
    case 'R':
      if (state != ST_FAULT) { reply("OK"); break; }
      motorOff();
      state = homed ? ST_READY : ST_NOT_HOMED;
      if (homed) { targetMm = lengthMm(); tracking = true; }
      reply("OK");
      break;
    default: reply("ERR unknown");
  }
}

void pollSerial() {
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\r') continue;
    if (c == '\n') { rxBuf[rxLen] = 0; handleLine(rxBuf); rxLen = 0; }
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
  uint16_t flags = (homed ? 1 : 0) | (imuOk() ? 32 : 0) | (bleConnected ? 256 : 0) | (pwmNow != 0 ? 512 : 0);
  char buf[140];
  snprintf(buf, sizeof(buf), "ST %.4f %.4f %.4f %.4f 0.0 %.2f %.2f %u %u",
           qw, qx, qy, qz, lengthMm(), targetMm, state, flags);
  reply(buf);
}

void sendExtra() {
  char buf[80];
  snprintf(buf, sizeof(buf), "EX %ld %.0f %d %d %d", counts(), pwmNow,
           analogRead(PIN_FSR[0]), analogRead(PIN_FSR[1]), analogRead(PIN_FSR[2]));
  reply(buf);
}

// ---------------------------------------------------------------- Setup / loop
void setup() {
  // motor off first: M0 through the PWM channels, M1 held low
  ledcAttach(PIN_MOT1, PWM_FREQ, PWM_BITS);
  ledcAttach(PIN_MOT2, PWM_FREQ, PWM_BITS);
  setMotor(0);
  pinMode(PIN_M1A, OUTPUT); digitalWrite(PIN_M1A, LOW);
  pinMode(PIN_M1B, OUTPUT); digitalWrite(PIN_M1B, LOW);

  Serial.begin(115200);
  prefs.begin("hairbarbot", false);
  countsPerMm = prefs.getFloat("cpm", DEFAULT_COUNTS_PER_MM);

  ESP32Encoder::useInternalWeakPullResistors = puType::up;
  encoder.attachFullQuad(PIN_ENCA, PIN_ENCB);
  encoder.setFilter(250);                            // ignore glitches shorter than ~3 us
  encoder.clearCount();

  pinMode(PIN_HALL, INPUT);                          // not used yet
  for (uint8_t p : PIN_FSR) pinMode(p, INPUT);
  analogReadResolution(12);

  startImu();
  setupBluetooth();
  char buf[64];
  snprintf(buf, sizeof(buf), "Counts per mm: %.2f%s", countsPerMm,
           countsPerMm == DEFAULT_COUNTS_PER_MM ? " (placeholder, set with K)" : "");
  reply(buf);
  reply("HairBarbot Rev 3 ready - send H to home the rollers");
}

void loop() {
  pollSerial();
  pollBluetooth();
  pollImu();
  unsigned long now = millis();
  if (now - lastControlMs >= CONTROL_MS) { lastControlMs = now; controlMotor(); }
  if (now - lastStatusMs >= STATUS_MS) { lastStatusMs = now; sendStatus(); }
  if (now - lastExtraMs >= EXTRA_MS) { lastExtraMs = now; sendExtra(); }
}
