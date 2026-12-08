#!/usr/bin/env python3
"""Send the guard to its furthest extension (1 3/4", about 44 mm), motor only (no Hall sensor needed).

    python extend_max.py --port COM4            home to 1/2", then out to the longest length
    python extend_max.py --port COM4 --back     and come back to 1/2" afterwards (press Enter when you're done)

Uses the guard firmware's HOME (gentle push into the 1/2" stop) and MOVE (encoder-counted move).
Put it in the same folder as hairbarbot_serial.py and displacement_test.py. 12 V on the DC jack.
"""
import argparse
from displacement_test import connect, command, go_home

HOME_MM, MAX_MM = 12.7, 44.45


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port")
    ap.add_argument("--back", action="store_true", help="return to 1/2\" when you press Enter")
    a = ap.parse_args()
    b = connect(a.port)
    go_home(b)
    stroke = round(MAX_MM - HOME_MM - 0.05, 2)          # stay a hair inside the firmware's limit
    print(f"Moving out {stroke} mm to the longest length...")
    ok, lines = command(b, f"MOVE {stroke}")
    if ok:
        enc = next((float(l.split()[2]) for l in lines if l.startswith("MOVED")), stroke)
        print(f"At the longest length: the encoder says it moved {enc:.2f} mm (guard about {HOME_MM + enc:.1f} mm).")
    if a.back:
        input("Press Enter to go back to 1/2\"...")
        go_home(b)
        print("Back at 1/2\".")


if __name__ == "__main__":
    main()
