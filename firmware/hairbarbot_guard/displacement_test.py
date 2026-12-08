#!/usr/bin/env python3
"""HairBarbot guard: displacement test. You give distances, the guard moves, you measure with calipers,
and it shows how far each move was from what you asked for.

Motor test only: it uses the firmware's MOVE command (encoder counts, no Hall zeroing, no IMU).
Needs the guard firmware (HairBarbot_guard, with MOVE) on the board and 12 V on the DC jack.

    python displacement_test.py --port COM4                         type a distance each time
    python displacement_test.py --port COM4 --moves "5 5 5 -3 -3 4"
    python displacement_test.py --port COM4 --moves "5 -5" --repeat 5
    python displacement_test.py --port COM4 --hall                  use normal lengths (Hall zero first) instead
    python displacement_test.py --port COM4 --delta                 you type how far it MOVED (zero your calipers or
                                                                    dial indicator before each move), not the length

Measure the guard the SAME way every time (same spot, same caliper jaws, don't push the guard).
The first move after HOME counts as a direction change (homing moves inward), so it shows the play too.
Results are saved to displacement_test_<time>.csv.
"""
import argparse, csv, statistics, sys, time
from hairbarbot_serial import Board

HOME_MM, MAX_MM = 12.7, 44.45


def ask_mm(prompt):
    while True:
        a = input(prompt).strip().lower()
        if a in ("", "s", "skip"):
            return None
        if a in ("q", "quit"):
            raise KeyboardInterrupt
        try:
            return float(a)
        except ValueError:
            print("   type the reading in mm (e.g. 17.85), Enter to skip, q to stop")


def connect(port):
    b = Board(port, verbose=False)
    b.wait_line(0, ("Every length change", "REF", "ERR IMU"), 8)   # the board restarts when the port opens
    for _ in range(3):
        b.send("STREAM 1")
        if b.wait_ready(2):
            break
    time.sleep(0.3)
    return b


def command(b, line, timeout=60):
    """Send a command, wait for DONE (or an error). Returns (ok, list of lines)."""
    i = b.mark()
    b.send(line)
    end = b.wait_line(i, ("DONE", "ERR", "FAULT"), timeout)
    lines = b.lines[i:]
    if end is None:
        print(f"   no answer to {line} after {timeout} s")
        return False, lines
    if not end.startswith("DONE"):
        print(f"   board: {end}")
        if end.startswith("FAULT"):
            print("   (send R in the serial monitor, or restart this script, to clear the fault)")
        return False, lines
    return True, lines


def go_home(b):
    print("Going to 1/2\" (gentle push into the hard stop)...")
    ok, _ = command(b, "HOME")
    if not ok:
        sys.exit("Couldn't home. Check 12 V on the DC jack and the motor wires.")


def summary(rows, cpm):
    done = [r for r in rows if r["measured_move"] is not None]
    if not done:
        print("\nNo measured moves.")
        return
    errs = [r["error"] for r in done]
    print("\n" + "=" * 70 + "\nSUMMARY\n" + "=" * 70)
    print(f"moves measured: {len(done)}")
    print(f"error per move: average {statistics.mean(errs):+.3f} mm, average size {statistics.mean(abs(e) for e in errs):.3f} mm, "
          f"worst {max(errs, key=abs):+.3f} mm")
    same = [r for r in done if not r["reversal"]]
    rev = [r for r in done if r["reversal"]]
    if same and rev:
        s_same = statistics.mean(r["short"] for r in same)
        s_rev = statistics.mean(r["short"] for r in rev)
        print(f"   same direction as the move before: comes up short by {s_same:+.3f} mm on average")
        print(f"   right after a direction change:     comes up short by {s_rev:+.3f} mm on average")
        print(f"   -> play between the nut and the guard: about {s_rev - s_same:.2f} mm, lost each time the direction changes")
    if len(same) >= 2 and sum(abs(r["asked"]) for r in same) > 0:
        scale = sum(r["measured_move"] * r["asked"] for r in same) / sum(r["asked"] ** 2 for r in same)
        print(f"scale (same-direction moves): the guard moves {scale:.3f} mm per mm asked")
        if cpm and abs(scale - 1) > 0.01:
            print(f"   -> CPM {cpm:.0f} would be better as {cpm / scale:.0f}  (send 'CPM {cpm / scale:.0f}' in the serial monitor)")
    last = done[-1]
    print(f"drift: after all moves the guard is {last['drift']:+.3f} mm from where the asked distances add up to")
    if any(abs(e) > 0.3 for e in errs):
        print("Errors over 0.3 mm: check the measuring spot first, then friction/binding and the encoder wiring.")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", help="COM4, /dev/cu.usbserial-..., found by itself if left out")
    ap.add_argument("--moves", help='distances in mm, e.g. "5 5 -3 4" (+ = longer). Left out = type them one by one')
    ap.add_argument("--repeat", type=int, default=1, help="run the --moves list this many times")
    ap.add_argument("--hall", action="store_true", help="normal length commands (Hall zero before each) instead of MOVE")
    ap.add_argument("--delta", action="store_true", help="type the distance moved (calipers zeroed before each move) "
                                                          "instead of the guard length")
    a = ap.parse_args()

    b = connect(a.port)
    go_home(b)
    cpm = b.s.get("cpm")
    print(f"Guard at 1/2\" ({HOME_MM} mm by the encoder). Counts per mm on the board: {cpm or '?'}")
    ref = 0.0 if a.delta else None
    if a.delta:
        print("Before each move, zero your calipers / dial indicator on the guard; after it, type the reading.")
    while ref is None:
        ref = ask_mm("Measure the guard now (mm): ")
    queue = [float(x) for x in (a.moves or "").replace(",", " ").split()] * a.repeat
    interactive = not queue

    rows, enc_pos, meas_prev, sum_asked, last_dir = [], HOME_MM, ref, 0.0, -1   # homing moved inward
    print("\n  #   asked    encoder   measured   moved      error    total drift")
    try:
        while True:
            if interactive:
                t = input("\ndistance in mm (+ longer, - shorter), h = home, q = quit: ").strip().lower()
                if t in ("q", "quit", ""):
                    if t == "":
                        continue
                    break
                if t in ("h", "home"):
                    go_home(b)
                    enc_pos, last_dir = HOME_MM, -1
                    r = 0.0 if a.delta else ask_mm("Measure the guard now (mm): ")
                    if r is not None:
                        meas_prev, ref, sum_asked = r, r, 0.0
                    continue
                try:
                    d = float(t)
                except ValueError:
                    print("   type a number like 5 or -3")
                    continue
            else:
                if not queue:
                    break
                d = queue.pop(0)
            target = enc_pos + d
            if target < HOME_MM + 0.2 or target > MAX_MM:
                print(f"   skipped: that would end at {target:.2f} mm (allowed {HOME_MM + 0.2:.1f} to {MAX_MM}). Use h for 1/2\".")
                continue
            if a.hall:
                ok, lines = command(b, f"L {target:.2f}")
                enc_move = (b.s.get("guard") or target) - enc_pos
            else:
                ok, lines = command(b, f"MOVE {d:.3f}")
                enc_move = next((float(l.split()[2]) for l in lines if l.startswith("MOVED")), d)
            if not ok:
                break
            enc_pos += enc_move
            dirn = 1 if d > 0 else -1
            reversal = dirn != last_dir
            last_dir = dirn
            if a.delta:
                mv = ask_mm(f"   moved {d:+.2f} mm. How far did it really move (mm, + longer), Enter to skip: ")
                if mv is not None and meas_prev is None:
                    meas_prev = ref + sum_asked            # after a skipped reading, carry on from where it should be
                m = None if mv is None else meas_prev + mv
            else:
                m = ask_mm(f"   moved {d:+.2f} mm. Measure the guard (mm), Enter to skip: ")
            sum_asked += d
            if m is None:
                rows.append(dict(n=len(rows) + 1, asked=d, encoder=enc_move, measured=None, measured_move=None,
                                 error=None, short=None, drift=None, reversal=reversal))
                meas_prev = None
                continue
            moved = m - meas_prev if meas_prev is not None else None
            err = moved - d if moved is not None else None
            drift = m - (ref + sum_asked)
            short = (d - moved) * dirn if moved is not None else None      # + = came up short of the distance asked
            rows.append(dict(n=len(rows) + 1, asked=d, encoder=enc_move, measured=m, measured_move=moved,
                             error=err, short=short, drift=drift, reversal=reversal))
            meas_prev = m
            print(f"{len(rows):3d}  {d:+7.2f}  {enc_move:+8.3f}  {m:8.2f}  "
                  f"{'   ?    ' if moved is None else f'{moved:+8.3f}'}  {'   ?    ' if err is None else f'{err:+8.3f}'}  {drift:+8.3f}"
                  + ("   (direction changed)" if reversal else ""))
    except KeyboardInterrupt:
        print("\nstopped")
        b.send("STOP")
    summary(rows, cpm)
    fn = f"displacement_test_{time.strftime('%Y%m%d_%H%M%S')}.csv"
    with open(fn, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["n", "asked", "encoder", "measured", "measured_move", "error", "short", "drift", "reversal"])
        w.writeheader()
        w.writerows(rows)
    print(f"saved {fn}")


if __name__ == "__main__":
    main()
