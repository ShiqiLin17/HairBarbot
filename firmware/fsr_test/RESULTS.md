# FSR test results: divider resistor and touch thresholds

These are the bench results for the three force sensors (FSRs) on the cutter guard. Use them when writing the
contact-detection firmware. The tests used [`fsr_test.ino`](fsr_test.ino) and
[`pc/fsr_test_gui.py`](../../pc/fsr_test_gui.py). The raw logs are in `pc/fsr_logs/`.

## Use these values

| Setting | Value | Why |
|---|---|---|
| Divider resistor (R2, R5, R6) | **33 kΩ** | Light presses still read above 1 V, and the firmest press reached 3.04 V without hitting the ADC limit (~3.1 V) |
| Filter capacitor | 100 nF (unchanged) | No mains hum with the correct ground. The time constant is at most 3.3 ms |
| ADC read | `analogReadMilliVolts()`, 11 dB attenuation, 12-bit, average of 8 reads | Same as the test. The thresholds below are in calibrated mV, not raw counts |
| Sample rate | ≥ 200 Hz per channel | The debounce times below assume 5 ms samples |
| **Touch ON** | **≥ 500 mV for 30 ms** (6 samples in a row) | 330 mV above the highest noise reading. The lightest held press was 1018 mV |
| **Touch OFF** | **< 300 mV for 10 ms** (2 samples in a row) | 127 mV above the highest noise reading. It ignores the 10–20 ms bounce when a finger is lifted |
| No touch reads | 142 mV | 0 V on this ESP32 reads as 142 mV, not 0 |

With 33 kΩ and Vcc = 3.3 V, ON at 500 mV means an FSR resistance ≤ 185 kΩ, and OFF at 300 mV means ≥ 330 kΩ.
For other cases use `R_fsr = 33k × (3300 − V) / V`.

**Safety note:** the debounce is deliberately uneven. A touch must hold for 30 ms before it counts, but losing
contact is accepted after 10 ms. If the blade's on/off depends on contact, the blade turns off quickly, and
bounce on release can't briefly turn it back on.

```cpp
// Per channel, called every 5 ms. mv = analogReadMilliVolts() average.
const uint16_t TOUCH_ON_MV = 500, TOUCH_OFF_MV = 300;
const uint8_t  ON_SAMPLES = 6, OFF_SAMPLES = 2;   // 30 ms, 10 ms at 200 Hz
struct Touch { bool on = false; uint8_t n = 0; };

bool updateTouch(Touch &t, uint16_t mv) {
  if (!t.on) { t.n = (mv >= TOUCH_ON_MV) ? t.n + 1 : 0; if (t.n >= ON_SAMPLES)  { t.on = true;  t.n = 0; } }
  else       { t.n = (mv <  TOUCH_OFF_MV) ? t.n + 1 : 0; if (t.n >= OFF_SAMPLES) { t.on = false; t.n = 0; } }
  return t.on;
}
```

### How this fits the existing code (main, Dec 8)

The current code reads the pads with `analogRead()`, which gives **raw counts (0–4095), not mV**:

| Where | Setting | Raw counts | About (mV)* | Compared with these results |
|---|---|---|---|---|
| `pc/config.py` | `FSR_ON` | 600 | ~450–600 | OK: well above noise (≤ 173 mV) and below the lightest press (1018 mV) |
| `pc/config.py` | `FSR_OFF` | 400 | ~300–450 | OK |
| `pc/config.py` | `CONTACT_SETTLE_S` | 0.15 s | | Stricter than the 30 ms ON debounce. Fine for the laptop's decision |
| `firmware/hairbarbot_handheld` | `FSR_MIN_FW` | 300 | ~250–400 | OK as the firmware's last check before running the clipper |
| `firmware/hairbarbot_guard/hairbarbot_serial.py` | `FSR_PRESSED` | 600 | ~450–600 | OK |

\* The ESP32 ADC at 11 dB is about 1.3 counts per mV in the middle of the range, but it varies from chip to chip
and isn't linear near 0 V. These are estimates, not measured on this board. So the existing thresholds fit a
33 kΩ divider and don't need changing. For exact numbers, either switch the firmware to `analogReadMilliVolts()`
and use the mV values above, or log raw counts with the test firmware. The handheld firmware uses only two pads
(IO36, IO39); IO34 is used only when `USE_THIRD_PAD = true`.

## The test these values come from (2026-12-08, 33 kΩ on all three channels)

Log file: `pc/fsr_logs/20261208_175739_press_R10k_10k_10k.csv`. It was 40.5 s at 200 Hz, with presses held for
about 1–1.5 s on one FSR at a time.

> **The resistor values written in that log are wrong.** The GUI's "Fixed R" boxes still said 10k, so the
> header, the file name and the `rfsr*_ohm` columns use 10 kΩ. The voltages are correct. All resistances below
> were recalculated with 33 kΩ.

**When nothing is pressed** (about 31 s per channel):

| Channel | Pin | Average | 99.9th percentile | Highest |
|---|---|---|---|---|
| TOUCH1 | IO36 (VP) | 142 mV | 156 mV | 164 mV |
| TOUCH2 | IO39 (VN) | 142 mV | 154 mV | 173 mV |
| TOUCH3 | IO34 | 142 mV | 157 mV | 165 mV |

There was no crosstalk: pressing one FSR never moved the other two channels.

**Presses** (the steady level is the middle 60% of each press):

| Channel | Presses | Steady level (median) | Lowest steady level | Peak | FSR resistance range |
|---|---|---|---|---|---|
| TOUCH1 | 4, plus 3 short taps | 2.48–2.98 V | 1.21 V | 3.04 V | 2.8k–57k |
| TOUCH2 | 5 | 1.35–2.89 V | **1.02 V** (lightest press, at 28 s) | 2.97 V | 3.7k–74k |
| TOUCH3 | 4 | 1.74–3.00 V | 1.58 V | 3.03 V | 2.9k–36k |

Signals rise from 0.3 V to 1 V in 0–40 ms, and fall from 1 V to 0.3 V in 0–50 ms.

**Detection settings tried on this recording:**

| ON / OFF | ON debounce / OFF debounce | Presses found (T1/T2/T3) | Notes |
|---|---|---|---|
| 300 / 200 mV | none | 8 / 5 / 5 | TOUCH3 has a 10 ms glitch at the start of a press, and TOUCH1 bounces on release |
| 500 / 300 mV | none | 8 / 5 / 4 | Lift-off bounce on TOUCH1 is still counted as a separate press |
| **500 / 300 mV** | **30 / 10 ms** | **6 / 5 / 4** | **Recommended.** Every real contact counts once |
| 500 / 300 mV | 100 / 10 ms | 5 / 5 / 4 | Also drops a 50 ms brush, but adds 100 ms delay to every touch |
| 1000 / 500 mV | 30 / 10 ms | 7 / 6 / 4 | Too high: the lightest press (TOUCH2 at 28 s) breaks into two |

TOUCH1's two extra events with the recommended settings are real touches, not noise: a 50 ms brush at 3.4 s and a
0.24 s tap just before the 6.0 s press. Both have smooth rises and falls up to 1.1–1.7 V. If short brushes
shouldn't count as contact, increase the ON debounce. That costs delay on every touch.

## Resistor comparison (TOUCH3, 2026-12-07)

| R | Log file | What we saw |
|---|---|---|
| 5.1k | `20261207_185059_press_R5.1k.csv` | Light touches only reached 0.18–0.39 V and dropped back to the floor during the touch. Too small for touch detection |
| 10.2k | `20261207_184035_press_R10.2k.csv` | Firm presses sat at 2.6–2.99 V, close to the ADC limit |
| 22k | `20261207_185415_press_R22k.csv` | Clean. A light touch of ~45 kΩ would read about 1.1 V, compared with 0.3 V at 5.1k |
| **33k** | `20261208_175739_press_R10k_10k_10k.csv` | **Chosen.** Light presses read above 1 V, and nothing hit the ADC limit |

A larger resistor helps because the no-touch reading is always 142 mV (the FSR is open), while a light touch
produces a larger voltage. Going much above 33k gains little. An FSR stays open until a minimum force and then
drops to roughly 100 kΩ or less, and a larger resistor would also push firm presses into the ADC limit.

## Problems to avoid

- **A pin labelled GND that wasn't connected to ground.** The first logs (2026-12-07 18:09–18:35) show a
  60 Hz pattern (it repeats every 10 samples at 200 Hz) and presses stuck exactly at 3.165 V. That's what a pin
  connected to nothing looks like. If an idle channel isn't flat at 142 mV, check that the resistor really goes
  to the ESP32's GND before changing anything else. Ignore those logs.
- **Pins.** Only ADC pins work: IO36 = **VP**, IO39 = **VN**, IO34. GPIO 16–19 and 21–23 can't read voltages,
  and 21/22 are the IMU's I2C lines.
- **Flashing this board.** It doesn't enter upload mode by itself. Hold BOOT until "Writing at…" appears, then
  release it and press EN/RST.

## Not tested yet

- Pressing **through the guard and hair** rather than with a bare finger. The force reaching the FSR will be
  lower, so test again with the final guard before trusting the 500 mV threshold.
- Long holds (FSR readings drift under steady load) and temperature.
- Differences between individual FSRs: only one press session per channel.
- Behaviour with the motor and the clipper running (electrical noise on the ADC).
