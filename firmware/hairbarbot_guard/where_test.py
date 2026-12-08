#!/usr/bin/env python3
"""HairBarbot: test WHERE the Flowbee is on the head (IMU only). The guard never moves.

This script only reads the IMU. It never sends a length / home / zero command, so the motor stays still
(USB power alone is enough: no 12 V needed).

  pip install pyserial            (and matplotlib for 'plot')
  python where_test.py            (finds the Maker-ESP32 by itself, or --port COM5)

Commands:
  setup        hold the cutter on the top of your head, then on your forehead (once; saved)
  ref          forehead again (head moved, or the heading drifted)
  where        live: region, yaw / pitch, position in cm on the head   (Ctrl-C to stop)
  where log    same + save every reading to where_<time>.csv
  test [n]     accuracy test at 6 known spots, n rounds (test 3 shows repeatability), saved to a CSV
  plot         live top + side view of the head
  quit
"""
import argparse
import time

import hairbarbot_serial as hb    # same folder: board link, head math, live display, test, plot

MOTION = ("L", "LI", "G", "H", "HOME", "ZERO", "HALLCAL", "M100")   # never sent from here

HELP = """commands:
  setup        top of the head, then forehead (once; saved)
  ref          forehead again (head moved, or the heading drifted)
  where        live: region, yaw / pitch, position in cm on the head (Ctrl-C to stop)
  where log    same, and save every reading to where_<time>.csv
  test [n]     accuracy test at 6 known spots (test 3 = 3 rounds, shows repeatability)
  plot         live top + side view of the head (pip install matplotlib)
  quit"""


def main():
    ap = argparse.ArgumentParser(description="HairBarbot: where is the Flowbee on the head (IMU only, no movement)")
    ap.add_argument("--port", help="serial port (COM5, /dev/ttyUSB0, /dev/cu.usbserial-...)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--head", choices=sorted(hb.HEADS), default="average", help="head size for the cm positions")
    ap.add_argument("--sim", help=argparse.SUPPRESS)
    a = ap.parse_args()
    hb.HEAD_SIZE = hb.HEADS[a.head]

    board = hb.Board(a.port, a.baud, a.sim)
    real_send = board.send

    def safe_send(line):                       # belt and braces: nothing here may move the guard
        word = line.strip().split(" ")[0].upper() if line.strip() else ""
        if word in MOTION or hb.re.fullmatch(r"[\d.]+", word or "x"):
            print(f"(not sent: '{line}' would move the guard)")
            return
        real_send(line)
    board.send = safe_send

    board.wait_line(0, ("Every length change", "REF", "ERR IMU"), 6)
    for _ in range(3):
        board.send("STREAM 1")
        if board.wait_ready(2):
            break
    time.sleep(0.3)
    if not board.imu_fresh():
        print("No IMU data yet. Check the BNO055 wiring (I2C: SDA IO21, SCL IO22, Vin 3V3, GND).")

    head = hb.HeadLocator()
    if board.s["ref"] is None:
        i = board.mark()
        board.send("REF?")
        board.wait_line(i, ("REF",), 2)
    if head.axis is not None and board.s["ref"]:
        head.set_ref(board.s["ref"])
        print("Using the saved setup and the forehead pose from power-up. 'ref' to redo the forehead.")
    else:
        print("First time: run 'setup' (top of the head, then forehead).")
    print("The guard will not move from this script.\n" + HELP)

    while True:
        cmd = hb.ask("\nwhere-test> ").strip()
        word, _, rest = cmd.partition(" ")
        word = word.lower()
        if word in ("q", "quit", "exit"):
            break
        elif word == "setup":
            hb.imu_setup(board, head, force_top=True)
        elif word == "ref":
            if head.axis is None:
                print("Run 'setup' first.")
            else:
                hb.imu_setup(board, head)
        elif word == "where":
            if not head.ready():
                print("Run 'setup' first.")
            else:
                hb.live(board, head, log=rest.strip().lower() == "log")
        elif word == "test":
            hb.accuracy_test(board, head, int(rest) if rest.strip().isdigit() else 1)
        elif word == "plot":
            hb.live_plot(board, head)
        elif word in ("help", "?"):
            print(HELP)
        elif word:
            print("unknown command (help)")
    board.send("STREAM 0")


if __name__ == "__main__":
    main()
