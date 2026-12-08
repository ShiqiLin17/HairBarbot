/*
  HairBarbot - FSR divider test. Streams the three FSR divider voltages to the PC so we can pick
  the fixed resistor value. Use with pc/fsr_test_gui.py (or the Serial Monitor / Plotter at 115200).

  Wiring (same as the "BarBot Cutter Electronics" schematic, rev 4), for each FSR:
      3.3V ── FSR ──┬── ADC pin           (TOUCH1 = IO36, TOUCH2 = IO39, TOUCH3 = IO34)
                    ├── R (value under test) ── GND
                    └── 100 nF ── GND
  More force -> lower FSR resistance -> higher voltage.

  Output, one line per sample:   <millis>,<mV TOUCH1>,<mV TOUCH2>,<mV TOUCH3>
  Commands (send with newline):
    r <hz>   set the sample rate, 1..1000 Hz (default 200)
    a <n>    average n ADC reads per sample, 1..64 (default 8)
    p        pause streaming        s   resume streaming
    ?        print this help and the current settings (lines start with '#')
*/

const uint8_t FSR_PINS[3] = {36, 39, 34};   // TOUCH1, TOUCH2, TOUCH3 (ADC1, input-only pins)

uint32_t periodUs = 5000;   // 200 Hz
uint8_t avgCount = 8;
bool streaming = true;
uint32_t nextUs;
char buf[32];
uint8_t n = 0;

void printSettings() {
  Serial.printf("# fsr_test: rate=%lu Hz avg=%u streaming=%d pins=IO36,IO39,IO34\n",
                (unsigned long)(1000000UL / periodUs), avgCount, streaming);
  Serial.println("# commands: r <hz> | a <n> | p | s | ?");
}

uint32_t readMv(uint8_t pin) {
  uint32_t sum = 0;
  for (uint8_t i = 0; i < avgCount; i++) sum += analogReadMilliVolts(pin);   // factory-calibrated mV
  return sum / avgCount;
}

void handleCommand(char *cmd) {
  int v = atoi(cmd + 1);
  switch (cmd[0]) {
    case 'r': if (v >= 1 && v <= 1000) periodUs = 1000000UL / v; break;
    case 'a': if (v >= 1 && v <= 64) avgCount = v; break;
    case 'p': streaming = false; break;
    case 's': streaming = true; nextUs = micros(); break;
    case '?': break;
    default: Serial.println("# unknown command"); return;
  }
  printSettings();
}

void setup() {
  Serial.begin(115200);
  analogReadResolution(12);
  for (uint8_t i = 0; i < 3; i++) analogSetPinAttenuation(FSR_PINS[i], ADC_11db);   // 0..~3.1 V range
  delay(200);
  printSettings();
  nextUs = micros();
}

void loop() {
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\n' || c == '\r') {
      if (n) { buf[n] = 0; handleCommand(buf); n = 0; }
    } else if (n < sizeof(buf) - 1) {
      buf[n++] = c;
    }
  }

  if (streaming && (int32_t)(micros() - nextUs) >= 0) {
    nextUs += periodUs;
    if ((int32_t)(micros() - nextUs) > (int32_t)(10 * periodUs)) nextUs = micros();   // fell behind: resync
    uint32_t a = readMv(FSR_PINS[0]), b = readMv(FSR_PINS[1]), c = readMv(FSR_PINS[2]);
    Serial.printf("%lu,%lu,%lu,%lu\n", (unsigned long)millis(), (unsigned long)a, (unsigned long)b,
                  (unsigned long)c);
  }
}
