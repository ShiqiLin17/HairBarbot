# Carlos's firmware version (kept alongside the main one)

The team's main cutter firmware is [`../hairbarbot_handheld/`](../hairbarbot_handheld/hairbarbot_handheld.ino)
(Bryson's, branch `cutter-bluetooth-rev3`). This folder keeps **Carlos Zarate's version** from Dec 9, 2026,
which he made so it builds and runs from his laptop. It is based on the main firmware at 5ce4ca7 and keeps the
same USB and Bluetooth commands, so the BarBot app and `pc/app.py` work with either.

What it does differently (from its header):

- Every length change re-zeroes on the Hall sensor first, then moves out (hall mode on by default).
- `HOME` uses the Hall sensor and never touches the hard stop; `HALLCAL` isn't needed.
- Lengths shorter than the Hall zero go to the shortest reachable (trigger length + 0.5 mm).
- Automatic lengths (`G`, from the PC app) wait until the cutter is lifted (`LIFTWAIT 0` turns this off).
- A missing or stuck Hall reading faults (`NO_MAGNET`, `HALL_STUCK`) instead of pushing harder.

Build it like the main firmware (Arduino IDE: board **ESP32 Dev Module**, upload speed **115200**,
libraries **NimBLE-Arduino** and **ESP32Encoder**). Carlos builds it with PlatformIO (environment `final`).
