"""Write the haircut styles' guard lengths on a grid, for the Swift port's parity test.

The iPhone app's HaircutControl package (ios/CutterFusion/Sources/HaircutControl/Styles.swift) is a port of
pc/styles.py and the cut zone in pc/orientation.py. This script runs the Python originals and saves what they
give, and `swift test` checks the Swift port against it. Re-run it whenever pc/styles.py changes:

    pip install numpy
    python3 tools/style_golden.py

Output: ios/CutterFusion/Tests/HaircutControlTests/style_golden.json
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "pc"))

import orientation  # noqa: E402
import styles  # noqa: E402

OUT = os.path.join(ROOT, "ios", "CutterFusion", "Tests", "HaircutControlTests", "style_golden.json")

# Every built-in style, plus a custom one that uses all five regions differently and a fade.
PLANS = {key: {"lengths": s["lengths"], "fade_to": s["fade_to"]} for key, s in styles.STYLES.items()}
PLANS["custom_mixed"] = {
    "lengths": {"top": 24, "front": 22, "sides": 17, "back": 19, "nape": 14},
    "fade_to": 15.5,
}

YAWS = [y * 7.5 for y in range(-24, 25)]        # -180 .. 180
PITCHES = [p * 2.5 for p in range(0, 45)]       # 0 .. 110


def main():
    orientation.reset_zones()
    out = {"yaws": YAWS, "pitches": PITCHES, "plans": {}, "max_pitch": [orientation.max_pitch(y) for y in YAWS]}
    for key, plan in PLANS.items():
        rows = [[round(styles.guard_length(y, p, plan["lengths"], plan["fade_to"]), 6) for y in YAWS]
                for p in PITCHES]
        out["plans"][key] = {"lengths": plan["lengths"], "fade_to": plan["fade_to"], "rows": rows}
    out["regions"] = [[styles.region_name(y, p) for y in YAWS] for p in PITCHES]
    with open(OUT, "w") as f:
        json.dump(out, f)
    print(f"wrote {OUT}: {len(PLANS)} styles, {len(YAWS)} x {len(PITCHES)} spots")


if __name__ == "__main__":
    main()
