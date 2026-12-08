#!/usr/bin/env python3
"""HairBarbot guard: talk to the Hall + IMU firmware over USB serial.

What it does
  where     live: where on the head the Flowbee is (from the IMU) and the guard length
            (where log = also save every reading to a CSV file)
  test      accuracy test: hold the cutter at known spots (crown, ears, back, nape, forehead); reports the
            error at each, left/right symmetry and repeatability, saved to a CSV
  plot      live top + side view of the head with the cutter's dot (needs matplotlib)
  len X     set the guard length (25.4, 25.4mm, 1 1/4in, 3/4", 1-1/2in)
  seq       run a sequence of lengths automatically (e.g. 1/2", 1", 3/4") with a pause at each
  haircut   asks for side / top / back lengths, then changes the guard by itself as you move around the head
  setup     forehead + top-of-head poses so the IMU knows where it is (saved, do it once per mounting)
  cal       calipers: measure the trigger length and the counts per mm (saved on the board)
  status | raw <command> | help | quit

Location comes from the IMU only (no AprilTags yet). It assumes the head stays still and upright, and the
cutter sits flat on the scalp (pointing at the head's center). Same convention as the team's controller:
  yaw   0 = face, +90 = client's LEFT, 180 = back
  pitch 0 = crown (top), 90 = ear level

  pip install pyserial
  python hairbarbot_serial.py                    (finds the Maker-ESP32 by itself)
  python hairbarbot_serial.py --port COM5 haircut
"""
import argparse
import json
import math
import os
import re
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
IMU_FILE = os.path.join(HERE, "hairbarbot_imu.json")

FSR_PRESSED = 600            # a force pad above this = pressed (same as the team's FSR_ON)
REGION_DWELL_S = 0.6         # a new region must hold this long before the guard changes
HYST_DEG = 8.0               # and be this far inside it
TOP_PITCH_DEG = 40.0         # pitch below this (near the crown) = TOP
REGION_NAMES = {"TOP": "top", "FRONT": "front", "LEFT": "left side", "RIGHT": "right side", "BACK": "back"}

# Head as an ellipsoid (half-sizes in mm), ANSUR II medians (same table as the team README):
#   front-back = head length / 2, left-right = head width / 2, up = ear to top of the head.
#   Center at ear level. Used only to turn the direction into a position you can picture.
HEADS = {"female": (95.0, 73.5, 127.0), "male": (100.0, 77.0, 131.0), "average": (97.5, 75.0, 129.0)}
HEAD_SIZE = HEADS["average"]

# Accuracy test spots: (name, yaw, pitch, how to find it). Expected values are typical, not exact.
TEST_SPOTS = [
    ("crown", 0.0, 0.0, "top of the head, where the hair swirls"),
    ("left above ear", 90.0, 70.0, "left side, ~3 cm straight above the top of the ear"),
    ("right above ear", -90.0, 70.0, "right side, ~3 cm straight above the top of the ear"),
    ("back", 180.0, 80.0, "back of the head, middle, at the widest part"),
    ("nape", 180.0, 115.0, "back, middle, just above the neck hairline"),
    ("forehead", 0.0, 65.0, "middle of the forehead (where you did the setup)"),
]


# ----------------------------------------------------------------------------- small helpers
def quat_to_matrix(q):
    """(w, x, y, z) -> 3x3 rotation (IMU axes -> world axes), as nested lists."""
    w, x, y, z = q
    n = math.sqrt(w * w + x * x + y * y + z * z) or 1.0
    w, x, y, z = w / n, x / n, y / n, z / n
    return [[1 - 2 * (y * y + z * z), 2 * (x * y - w * z), 2 * (x * z + w * y)],
            [2 * (x * y + w * z), 1 - 2 * (x * x + z * z), 2 * (y * z - w * x)],
            [2 * (x * z - w * y), 2 * (y * z + w * x), 1 - 2 * (x * x + y * y)]]


def mv(R, v):   # R @ v
    return [sum(R[i][j] * v[j] for j in range(3)) for i in range(3)]


def mtv(R, v):  # R.T @ v
    return [sum(R[j][i] * v[j] for j in range(3)) for i in range(3)]


def unit(v):
    n = math.sqrt(sum(c * c for c in v)) or 1.0
    return [c / n for c in v]


def cross(a, b):
    return [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def inch_label(mm):
    """25.4 -> '1"', 31.75 -> '1-1/4"'; not a 1/4" step -> '1.10"'."""
    q = round(mm / 6.35)
    if abs(mm - q * 6.35) > 0.3:
        return f'{mm / 25.4:.2f}"'
    whole, rem = divmod(q, 4)
    frac = ["", "1/4", "1/2", "3/4"][rem]
    if whole == 0:
        return f'{frac}"'
    return f'{whole}"' if rem == 0 else f'{whole}-{frac}"'


def parse_length(text):
    """'25.4' or '25.4mm' -> mm.  '1 1/4in', '1-1/4"', '3/4in', '0.75in', '1/2' -> inches -> mm."""
    t = text.strip().lower().replace("”", '"')
    inches = '"' in t or "in" in t or "/" in t
    t = t.replace("mm", "").replace("inches", "").replace("inch", "").replace("in", "").replace('"', "").strip()
    t = t.replace("-", " ")
    m = re.fullmatch(r"(\d+(?:\.\d+)?)\s+(\d+)\s*/\s*(\d+)", t)
    if m:
        v = float(m[1]) + float(m[2]) / float(m[3])
    else:
        m = re.fullmatch(r"(\d+)\s*/\s*(\d+)", t)
        if m:
            v = float(m[1]) / float(m[2])
        else:
            m = re.fullmatch(r"\d+(?:\.\d+)?|\.\d+", t)
            if not m:
                raise ValueError(f"can't read length '{text}' (examples: 25.4, 25.4mm, 1 1/4in, 3/4\")")
            v = float(t)
    return v * 25.4 if inches else v


def direction(yaw, pitch):
    """(yaw, pitch) -> unit vector in head axes (x face, y client's left, z up)."""
    y, p = math.radians(yaw), math.radians(pitch)
    return [math.sin(p) * math.cos(y), math.sin(p) * math.sin(y), math.cos(p)]


def angle_deg(a, b):
    return math.degrees(math.acos(max(-1.0, min(1.0, dot(unit(a), unit(b))))))


def head_point(yaw, pitch, size=None):
    """Point on the (ellipsoid) head surface in that direction, mm: x front, y left, z up from ear level."""
    a, b, c = size or HEAD_SIZE
    n = direction(yaw, pitch)
    k = 1.0 / math.sqrt((n[0] / a) ** 2 + (n[1] / b) ** 2 + (n[2] / c) ** 2)
    return [k * v for v in n]


def place_text(p):
    """[x, y, z] mm -> '4.1 cm front, 6.9 cm left, 8.0 cm above ear level'"""
    fx = "front" if p[0] >= 0 else "back"
    fy = "left" if p[1] >= 0 else "right"
    fz = "above" if p[2] >= 0 else "below"
    return f"{abs(p[0]) / 10:4.1f} cm {fx}, {abs(p[1]) / 10:4.1f} cm {fy}, {abs(p[2]) / 10:4.1f} cm {fz} ear level"


def length_text(mm):
    return f"{mm:.2f} mm ({inch_label(mm)})"


# ----------------------------------------------------------------------------- board link
class Board:
    """Serial link to the firmware. A thread reads every line; data lines update self.s, the rest go to
    self.lines (for waiting) and are printed (unless quiet)."""

    def __init__(self, port=None, baud=115200, sim=None, verbose=True):
        self.verbose = verbose
        self.s = {"q": None, "t_q": 0.0, "fsr": (0, 0), "guard": None, "target": None, "state": 0,
                  "phase": "?", "hall": None, "zeroed": False, "trig": None, "cpm": None, "ref": None}
        self.lines = []
        self.cv = threading.Condition()
        self.live_line = False          # a \r status line is on screen: start events on a new line
        self.proc = None
        if sim:
            self.proc = subprocess.Popen([sim], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
            self._read = lambda: self.proc.stdout.readline()
            self._write = lambda b: (self.proc.stdin.write(b), self.proc.stdin.flush())
            print("Connected to the simulator.")
        else:
            import serial
            from serial.tools import list_ports
            if not port:
                port = self.find_port(list_ports)
            self.ser = serial.Serial(port, baud, timeout=0.2)
            self._read = self.ser.readline
            self._write = self.ser.write
            print(f"Connected to {port}. The board restarts now: guard at 1/2\", cutter on your forehead.")
        threading.Thread(target=self._reader, daemon=True).start()

    @staticmethod
    def find_port(list_ports):
        ports = list(list_ports.comports())
        for p in ports:   # Maker-ESP32 = CH340 (VID 1A86)
            if (p.vid == 0x1A86) or "CH340" in (p.description or "") or "USB-SERIAL" in (p.description or "").upper():
                return p.device
        if len(ports) == 1:
            return ports[0].device
        names = ", ".join(p.device for p in ports) or "none"
        sys.exit(f"Couldn't pick the board's port (found: {names}). Use --port, e.g. --port COM5 or /dev/ttyUSB0")

    def send(self, line):
        self._write((line + "\n").encode())

    def _reader(self):
        while True:
            try:
                raw = self._read()
            except Exception:
                time.sleep(0.1)
                continue
            if not raw:
                if self.proc and self.proc.poll() is not None:
                    return
                continue
            self._parse(raw.decode(errors="ignore").strip())

    def _parse(self, line):
        p = line.split()
        if not p:
            return
        try:
            if p[0] == "ST" and len(p) == 11:
                self.s.update(q=tuple(float(x) for x in p[1:5]), t_q=time.time(), fsr=(int(p[5]), int(p[6])),
                              guard=float(p[7]), target=float(p[8]), state=int(p[9]))
                return
            if p[0] == "GS" and len(p) == 6:
                self.s.update(phase=p[1], hall=float(p[2]), zeroed=p[3] == "1", trig=float(p[4]), cpm=float(p[5]))
                return
            if p[0] == "REF" and len(p) == 5:
                self.s["ref"] = tuple(float(x) for x in p[1:5])
        except ValueError:
            pass
        with self.cv:
            self.lines.append(line)
            self.cv.notify_all()
        if self.verbose:
            self.show(line)

    def show(self, line):
        if line.startswith("EVT "):
            line = self.describe(line)
            if not line:
                return
        if self.live_line:
            print()
            self.live_line = False
        print(f"  board: {line}" if not line.startswith("  ") else line)

    @staticmethod
    def describe(line):
        p = line.split()
        what = p[1]
        if what == "CHANGING":
            a = float(p[2]) if p[2] != "nan" else None
            b = float(p[3])
            return f"CHANGING LENGTH {inch_label(a) if a else '?'} -> {inch_label(b)}  ({b:.2f} mm)"
        if what == "ZEROING":
            return "  zeroing: in to the Hall magnet, then out across the trigger"
        if what == "ZEROED":
            return f"  zeroed at {float(p[2]):.2f} mm"
        if what == "MOVING":
            return f"  moving out to {float(p[2]):.2f} mm"
        if what == "HOMING":
            return "  going to 1/2\" (hard stop)"
        if what == "HOME":
            return f"  at 1/2\" ({float(p[2]):.2f} mm)"
        if what == "DONE":
            return f"  READY at {length_text(float(p[2]))}"
        if what == "SCAN":
            return "  learning the Hall sensor (first time only)"
        return line

    def mark(self):
        with self.cv:
            return len(self.lines)

    def wait_line(self, start, prefixes, timeout):
        """Wait for a line (after index start) beginning with one of prefixes. Returns it or None."""
        end = time.time() + timeout
        with self.cv:
            while True:
                for ln in self.lines[start:]:
                    if ln.startswith(prefixes):
                        return ln
                left = end - time.time()
                if left <= 0:
                    return None
                self.cv.wait(left)

    def wait_ready(self, timeout=10):
        end = time.time() + timeout
        while time.time() < end:
            if self.s["q"] is not None or self.s["guard"] is not None:
                return True
            time.sleep(0.1)
        return False

    def set_length(self, mm, timeout=40):
        """Blocking: zero + move. Returns True when the board reports DONE."""
        i = self.mark()
        self.send(f"L {mm:.2f}")
        ln = self.wait_line(i, ("DONE", "ERR", "FAULT"), timeout)
        return ln == "DONE"

    def busy(self):
        return self.s["state"] == 1 or self.s["phase"] in ("HOMING", "ZEROING", "MOVING", "SCAN")

    def pads_pressed(self):
        a, b = self.s["fsr"]
        return a > FSR_PRESSED and b > FSR_PRESSED

    def imu_fresh(self):
        return self.s["q"] is not None and time.time() - self.s["t_q"] < 0.5


# ----------------------------------------------------------------------------- where on the head (IMU only)
class HeadLocator:
    """face axis = the IMU direction pointing from the cutter INTO the scalp (found from the top-of-head pose).
    Head frame from the forehead pose: z = up (gravity), x = toward the face, y = client's left."""

    def __init__(self):
        self.axis = None
        self.ref = None
        if os.path.exists(IMU_FILE):
            try:
                d = json.load(open(IMU_FILE))
                self.axis = d.get("face_axis")
            except (OSError, ValueError):
                pass

    def ready(self):
        return self.axis is not None and self.ref is not None

    def set_ref(self, q_ref):
        self.ref = q_ref
        n = [-c for c in mv(quat_to_matrix(q_ref), self.axis)]      # head center -> forehead, world axes
        x = unit([n[0], n[1], 0.0])
        self.frame = (x, cross([0.0, 0.0, 1.0], x), [0.0, 0.0, 1.0])
        return n

    def locate(self, q):
        n = [-c for c in mv(quat_to_matrix(q), self.axis)]
        x, y, z = self.frame
        h = [dot(n, x), dot(n, y), dot(n, z)]
        yaw = math.degrees(math.atan2(h[1], h[0]))
        pitch = math.degrees(math.acos(max(-1.0, min(1.0, h[2]))))
        return yaw, pitch

    @staticmethod
    def raw_region(yaw, pitch):
        if pitch < TOP_PITCH_DEG:
            return "TOP"
        a = abs(yaw)
        if a <= 45:
            return "FRONT"
        if a >= 135:
            return "BACK"
        return "LEFT" if yaw > 0 else "RIGHT"

    def deep_region(self, yaw, pitch):
        """Region only if the point is HYST_DEG inside it (else None)."""
        r = self.raw_region(yaw, pitch)
        for dy in (-HYST_DEG, HYST_DEG):
            if self.raw_region(yaw + dy, pitch) != r:
                return None
        for dp in (-HYST_DEG, HYST_DEG):
            if self.raw_region(yaw, max(0.0, pitch + dp)) != r:
                return None
        return r


def average_q(board, seconds=0.5):
    """Average the orientation over a short time (cutter held still)."""
    qs, end = [], time.time() + seconds
    while time.time() < end:
        if board.imu_fresh():
            qs.append(board.s["q"])
        time.sleep(0.02)
    if not qs:
        return None
    q0 = qs[0]
    acc = [0.0] * 4
    for q in qs:
        sgn = 1 if dot(q, q0) >= 0 else -1
        acc = [a + sgn * c for a, c in zip(acc, q)]
    return tuple(unit(acc))


def ask(prompt):
    try:
        return input(prompt)
    except EOFError:
        return "q"


def imu_setup(board, head, force_top=False):
    """Forehead (reference) + top of head (finds which IMU axis points into the scalp; saved)."""
    if not board.imu_fresh():
        print("No IMU data. Check the BNO055 wiring: SDA IO21, SCL IO22 (STATUS shows 'IMU MISSING').")
        return False
    if head.axis is None or force_top:
        ask("Hold the cutter flat on the TOP of your head (crown), still, then press Enter ")
        q_top = average_q(board)
        head.axis = unit(mtv(quat_to_matrix(q_top), [0.0, 0.0, -1.0]))   # at the crown the cutter points straight down
        json.dump({"face_axis": head.axis}, open(IMU_FILE, "w"))
        print(f"  saved: the cutter points into the scalp along IMU axis ({head.axis[0]:+.2f}, {head.axis[1]:+.2f}, {head.axis[2]:+.2f})")
    ask("Hold the cutter flat on your FOREHEAD, still, then press Enter ")
    i = board.mark()
    board.send("REF")
    board.wait_line(i, ("REF", "ERR"), 3)
    q_ref = board.s["ref"] or average_q(board)
    n = head.set_ref(q_ref)
    if abs(n[2]) > 0.7:
        print("  WARNING: at the forehead the cutter seems to point mostly up or down. Run 'setup top' again.")
    print("  forehead recorded: yaw 0 = this direction. Keep your head still and upright from now on.")
    return True


# ----------------------------------------------------------------------------- live displays
def status_line(board, head, extra="", show_place=False):
    g = board.s["guard"]
    if board.busy():
        glen = "changing...      "           # the encoder shows the MOTOR while zeroing (slack), not the guard
    else:
        glen = length_text(g) if g is not None else "?"
    if head.ready() and board.imu_fresh():
        yaw, pitch = head.locate(board.s["q"])
        where = f"{REGION_NAMES[head.raw_region(yaw, pitch)]:<10} yaw {yaw:+5.0f}  pitch {pitch:4.0f}"
        if show_place:
            where += f" | {place_text(head_point(yaw, pitch))}"
    else:
        where = "location ?  (run setup)" if not head.ready() else "IMU data missing"
    pads = "pads ON " if board.pads_pressed() else "pads off"
    return f"{where} | guard {glen} | {pads} | {board.s['phase']:<7} {extra}"


def live(board, head, seconds=None, extra=lambda: "", log=False):
    """Print the location / length line until Ctrl-C (or for `seconds`). log=True: also save to a CSV."""
    tty = sys.stdout.isatty()
    end = time.time() + seconds if seconds else None
    last = 0
    f = None
    if log:
        name = os.path.join(HERE, time.strftime("where_%Y%m%d_%H%M%S.csv"))
        f = open(name, "w")
        f.write("time_s,region,yaw_deg,pitch_deg,x_mm,y_mm,z_mm,guard_mm,fsr_a,fsr_b,qw,qx,qy,qz\n")
        print(f"Logging to {name} (Ctrl-C to stop)")
    t0 = time.time()
    last_log = 0.0
    try:
        while end is None or time.time() < end:
            if f and head.ready() and board.imu_fresh() and time.time() - last_log >= 0.05:
                last_log = time.time()
                yaw, pitch = head.locate(board.s["q"])
                x, y, z = head_point(yaw, pitch)
                g = board.s["guard"]
                f.write(f"{last_log - t0:.2f},{head.raw_region(yaw, pitch)},{yaw:.1f},{pitch:.1f},{x:.0f},{y:.0f},{z:.0f},"
                        f"{'' if g is None else f'{g:.2f}'},{board.s['fsr'][0]},{board.s['fsr'][1]},"
                        + ",".join(f"{c:.4f}" for c in board.s["q"]) + "\n")
            line = status_line(board, head, extra(), show_place=True)
            if tty:
                print("\r" + line.ljust(150)[:150], end="", flush=True)
                board.live_line = True
                time.sleep(0.2)
            elif time.time() - last > 1.0:
                print(line)
                last = time.time()
            else:
                time.sleep(0.1)
    except KeyboardInterrupt:
        pass
    if f:
        f.close()
    if board.live_line:
        print()
        board.live_line = False


# ----------------------------------------------------------------------------- accuracy
def accuracy_test(board, head, rounds=1):
    """Hold the cutter at known spots; compare with the expected direction. Saves a CSV."""
    if not head.ready():
        print("Do 'setup' first (forehead + top of the head).")
        return
    print(f"Accuracy test: {len(TEST_SPOTS)} spots x {rounds} round(s). For each spot, place the cutter flat on the")
    print("head, hold it still, press Enter. 's' + Enter = skip a spot, q + Enter = stop. Keep your head still and upright.")
    rows = []
    name = os.path.join(HERE, time.strftime("accuracy_%Y%m%d_%H%M%S.csv"))
    for r in range(1, rounds + 1):
        for spot, ey, ep, how in TEST_SPOTS:
            a = ask(f"  [{r}] {spot.upper():<16} ({how}) ").strip().lower()
            if a == "q":
                break
            if a == "s":
                continue
            q = average_q(board, 0.7)
            if q is None:
                print("    no IMU data, skipped")
                continue
            yaw, pitch = head.locate(q)
            err = angle_deg(direction(yaw, pitch), direction(ey, ep))
            pm, pe = head_point(yaw, pitch), head_point(ey, ep)
            dist = math.sqrt(sum((u - v) ** 2 for u, v in zip(pm, pe)))
            rows.append((r, spot, ey, ep, yaw, pitch, err, dist, pm))
            print(f"    measured yaw {yaw:+6.1f} pitch {pitch:5.1f}   expected {ey:+6.1f} / {ep:5.1f}   "
                  f"off by {err:4.1f} deg (~{dist / 10:.1f} cm on the head)   at {place_text(pm)}")
        else:
            continue
        break
    if not rows:
        return
    with open(name, "w") as f:
        f.write("round,spot,expected_yaw,expected_pitch,yaw,pitch,error_deg,error_mm,x_mm,y_mm,z_mm\n")
        for r, spot, ey, ep, yaw, pitch, err, dist, pm in rows:
            f.write(f"{r},{spot},{ey},{ep},{yaw:.1f},{pitch:.1f},{err:.1f},{dist:.0f},{pm[0]:.0f},{pm[1]:.0f},{pm[2]:.0f}\n")
    print("\nSUMMARY")
    errs = [x[6] for x in rows]
    print(f"  vs expected spots: mean {sum(errs) / len(errs):.1f} deg, worst {max(errs):.1f} deg "
          f"(expected spots are typical positions, so part of this is where YOU put the cutter)")
    by = {}
    for x in rows:
        by.setdefault(x[1], []).append(x)
    L, R = by.get("left above ear"), by.get("right above ear")
    if L and R:
        ly = sum(x[4] for x in L) / len(L); ry = sum(x[4] for x in R) / len(R)
        lp = sum(x[5] for x in L) / len(L); rp = sum(x[5] for x in R) / len(R)
        print(f"  left/right symmetry: yaw {ly:+.1f} vs {ry:+.1f} (should be opposite: off by {abs(ly + ry):.1f} deg), "
              f"pitch {lp:.1f} vs {rp:.1f} (should match: off by {abs(lp - rp):.1f} deg)")
    if rounds > 1:
        print("  repeatability (same spot, different rounds = how much the reading moves):")
        for spot, xs in by.items():
            if len(xs) < 2:
                continue
            spread = max(angle_deg(direction(a[4], a[5]), direction(b[4], b[5])) for a in xs for b in xs)
            print(f"    {spot:<16} {spread:4.1f} deg across {len(xs)} tries")
    print(f"  saved: {name}")
    print("  Tips: big yaw errors everywhere = heading drift ('ref' again); errors only at the sides/back = the")
    print("  cutter isn't flat there; same error at every spot = the 'setup' poses were off (redo 'setup').")


# ----------------------------------------------------------------------------- live plot
def live_plot(board, head):
    """Top view + side view of the head with the cutter's position and a short trail."""
    if not head.ready():
        print("Do 'setup' first (forehead + top of the head).")
        return
    try:
        import matplotlib.pyplot as plt
        from matplotlib.patches import Ellipse
    except ImportError:
        print("Needs matplotlib:  pip install matplotlib")
        return
    a, b, c = HEAD_SIZE
    plt.ion()
    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(10, 5.6))
    fig.subplots_adjust(top=0.78, bottom=0.03, left=0.03, right=0.97, wspace=0.08)
    ax1.add_patch(Ellipse((0, 0), 2 * b, 2 * a, fill=False, lw=1.5))          # top view: y across, x up (face up)
    ax1.set_title("Top view (face up, client's left on the left)", fontsize=10)
    ax1.set_xlim(b * 1.4, -b * 1.4)                                           # client's left on the screen's left
    ax1.set_ylim(-a * 1.3, a * 1.3)
    ax1.text(0, a * 1.15, "face", ha="center")
    ax2.add_patch(Ellipse((0, 0), 2 * a, 2 * c, fill=False, lw=1.5))          # side view from the client's left
    ax2.axhline(0, color="0.8", lw=0.8)
    ax2.set_title("Side view from the client's left (face on the left)", fontsize=10)
    ax2.set_xlim(a * 1.4, -a * 1.4)                                           # standing at their left: face on your left
    ax2.set_ylim(-c * 1.1, c * 1.3)
    ax2.text(a * 1.05, 0, "face", va="center", ha="right")
    ax2.text(-a * 1.05, 4, "ear level", fontsize=8, color="0.5", va="bottom")
    for ax in (ax1, ax2):
        ax.set_aspect("equal")
        ax.set_xticks([]); ax.set_yticks([])
    trail1, = ax1.plot([], [], "-", color="0.6", lw=1)
    trail2, = ax2.plot([], [], "-", color="0.6", lw=1)
    dot1, = ax1.plot([], [], "o", ms=12)
    dot2, = ax2.plot([], [], "o", ms=12)
    title = fig.suptitle("", fontsize=11)
    hist = []
    print("Plot window open. Close it (or Ctrl-C here) to stop.")
    try:
        while plt.fignum_exists(fig.number):
            if board.imu_fresh():
                yaw, pitch = head.locate(board.s["q"])
                x, y, z = head_point(yaw, pitch)
                hist = (hist + [(x, y, z)])[-60:]
                xs, ys, zs = zip(*hist)
                trail1.set_data(ys, xs); dot1.set_data([y], [x])
                trail2.set_data(xs, zs); dot2.set_data([x], [z])
                g = board.s["guard"]
                gl = "changing" if board.busy() else (length_text(g) if g is not None else "?")
                title.set_text(f"{REGION_NAMES[head.raw_region(yaw, pitch)]}   yaw {yaw:+.0f}  pitch {pitch:.0f}   "
                               f"guard {gl}\n{place_text((x, y, z))}")
            fig.canvas.draw_idle()
            plt.pause(0.1)
    except KeyboardInterrupt:
        pass
    plt.close(fig)


# ----------------------------------------------------------------------------- automations
def run_sequence(board, head, items, dwell):
    """items: list of mm. dwell: seconds at each (None = wait for Enter)."""
    for k, mm in enumerate(items, 1):
        print(f"\n[{k}/{len(items)}] CHANGING LENGTH to {length_text(mm)}")
        if not board.set_length(mm):
            print("Sequence stopped (see the board's message).")
            return
        if dwell is None:
            ask("  at length. Press Enter for the next one ")
        else:
            live(board, head, dwell)
    print("Sequence done.")


def haircut(board, head):
    if not head.ready():
        print("Do 'setup' first (forehead + top of the head).")
        return
    print("Lengths (examples: 3/4in, 1 1/4in, 25.4mm). Enter = same as the line above.")
    try:
        side = parse_length(ask("  sides (left and right): "))
        top = parse_length(ask("  top: "))
        b = ask("  back (Enter = same as the sides): ").strip()
        back = parse_length(b) if b else side
        f = ask("  front / fringe (Enter = same as the top): ").strip()
        front = parse_length(f) if f else top
    except ValueError as e:
        print(e)
        return
    want = {"TOP": top, "FRONT": front, "LEFT": side, "RIGHT": side, "BACK": back}
    print("\nHaircut plan: " + ", ".join(f"{REGION_NAMES[r]} {inch_label(v)}" for r, v in want.items()))
    print("Move the cutter around the head. When the region changes, LIFT it off the head: the guard runs in")
    print("to zero before every change (it gets short for a moment). Ctrl-C to stop.\n")
    if not board.pads_pressed() and max(board.s["fsr"]) < 50:
        print("(Force pads read ~0: if they aren't wired, changes happen without waiting for a lift.)")

    region = cand = None
    cand_t = 0.0
    msg = ""
    pending = None            # length this region needs
    changing = None           # thread doing the change
    result = {"len": None}    # last length the board confirmed (DONE)

    def change(mm):
        result["len"] = mm if board.set_length(mm) else None
    tty = sys.stdout.isatty()
    last_print = 0.0
    try:
        while True:
            now = time.time()
            if board.imu_fresh():
                yaw, pitch = head.locate(board.s["q"])
                deep = head.deep_region(yaw, pitch)
                if deep and deep != region:
                    if deep != cand:
                        cand, cand_t = deep, now
                    elif now - cand_t >= REGION_DWELL_S:
                        old = region
                        region = deep
                        board.show(f"  -> {REGION_NAMES[region].upper()}  (yaw {yaw:+.0f}, pitch {pitch:.0f})"
                                   + (f", was {REGION_NAMES[old]}" if old else ""))
                elif deep == region:
                    cand = None
            if region:
                pending = want[region]
            busy = changing is not None and changing.is_alive()
            at_len = pending is not None and result["len"] is not None and abs(result["len"] - pending) < 0.05
            if busy:
                msg = f"CHANGING LENGTH to {inch_label(pending)}..."
                if board.pads_pressed():
                    msg = "!! LIFT THE CUTTER: the guard is changing (it goes short while zeroing) !!"
            elif pending is not None and not at_len:
                if board.pads_pressed():
                    msg = f"LIFT the cutter: need {inch_label(pending)}"
                else:
                    mm = pending
                    result["len"] = None
                    changing = threading.Thread(target=change, args=(mm,), daemon=True)
                    changing.start()
                    msg = f"CHANGING LENGTH to {inch_label(mm)}..."
            elif pending is not None:
                msg = f"OK: {REGION_NAMES[region]} needs {inch_label(pending)}"
            else:
                msg = "place the cutter on the head"
            line = status_line(board, head, "| " + msg)
            if tty:
                print("\r" + line.ljust(140)[:140], end="", flush=True)
                board.live_line = True
            elif now - last_print > 1.0:
                print(line)
                last_print = now
            time.sleep(0.1)
    except KeyboardInterrupt:
        pass
    if board.live_line:
        print()
        board.live_line = False
    print("Haircut stopped.")


def caliper_cal(board):
    print("Calipers: measure the guard length the same way every time (the length the guard leaves).")
    i = board.mark()
    board.send("ZERO")
    ln = board.wait_line(i, ("OK zeroed", "ERR", "FAULT"), 40)
    if not ln or not ln.startswith("OK zeroed"):
        print("Zero failed.")
        return
    try:
        t = float(ask("  guard at the trigger now. Measured length (mm): "))
    except ValueError:
        print("Skipped.")
        return
    board.send(f"TRIGLEN {t:.2f}")
    time.sleep(0.3)
    goal = 38.1
    print(f"  going to {length_text(goal)}...")
    if not board.set_length(goal):
        return
    try:
        m = float(ask("  measured length now (mm): "))
    except ValueError:
        print("Skipped.")
        return
    cpm = board.s["cpm"] or 1178.0
    new = cpm * (goal - t) / (m - t)
    print(f"  commanded {goal - t:.2f} mm of travel, measured {m - t:.2f} mm -> counts/mm {cpm:.1f} -> {new:.1f}")
    board.send(f"CPM {new:.1f}")
    time.sleep(0.3)
    print("  saved on the board. Check with 'len 1in' and the calipers.")


# ----------------------------------------------------------------------------- main
HELP = """commands:
  where            live location (region, yaw/pitch, cm on the head) + guard length (Ctrl-C to stop)
  where log        same, and save every reading to where_<time>.csv
  test [rounds]    accuracy test at known spots (test 3 = 3 rounds, shows repeatability), saved to a CSV
  plot             live top + side view of the head (pip install matplotlib)
  len <length>     e.g. len 25.4   len 1 1/4in   len 3/4"   (zeroes first, then moves out)
  seq              run a list of lengths (asks for the list and the pause)
  haircut          side / top / back lengths, changes by itself as you move around the head
  setup            forehead + top of head (needed once; 'setup top' redoes the top step)
  ref              re-record the forehead only (head moved, or IMU heading drifted)
  cal              calipers: trigger length + counts/mm
  status           the board's full status      raw <cmd>   send any firmware command (HELP, HALL, HOME...)
  quit"""


def main():
    ap = argparse.ArgumentParser(description="HairBarbot guard + IMU over serial")
    ap.add_argument("--port", help="serial port (COM5, /dev/ttyUSB0, /dev/cu.usbserial-...)")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--head", choices=sorted(HEADS), default="average", help="head size for the cm positions")
    ap.add_argument("--sim", help=argparse.SUPPRESS)
    ap.add_argument("command", nargs="*", help="run this first, e.g. haircut")
    a = ap.parse_args()
    global HEAD_SIZE
    HEAD_SIZE = HEADS[a.head]

    board = Board(a.port, a.baud, a.sim)
    # the board restarts when the port opens: wait for its start-up text, then turn the data stream on
    board.wait_line(0, ("Every length change", "REF", "ERR IMU"), 6)
    for _ in range(3):
        board.send("STREAM 1")
        if board.wait_ready(2):
            break
    time.sleep(0.3)
    head = HeadLocator()
    if board.s["ref"] is None:
        i = board.mark()
        board.send("REF?")
        board.wait_line(i, ("REF",), 2)
    if head.axis is not None and board.s["ref"]:
        head.set_ref(board.s["ref"])
        print("IMU: using the saved axis and the forehead pose recorded at power-up ('ref' to redo it).")
    else:
        print("IMU: run 'setup' once (forehead + top of the head).")
    print(HELP)

    first = " ".join(a.command)
    while True:
        cmd = first or ask("\nhairbarbot> ").strip()
        first = ""
        word, _, rest = cmd.partition(" ")
        word = word.lower()
        try:
            if word in ("q", "quit", "exit"):
                break
            elif word == "where":
                live(board, head, log=rest.strip().lower() == "log")
            elif word == "test":
                accuracy_test(board, head, int(rest) if rest.strip().isdigit() else 1)
            elif word == "plot":
                live_plot(board, head)
            elif word == "len":
                mm = parse_length(rest)
                print(f"CHANGING LENGTH to {length_text(mm)}")
                board.set_length(mm)
            elif word == "seq":
                raw = ask("lengths, comma separated (e.g. 1/2in, 1in, 3/4in, 25.4): ")
                items = [parse_length(x) for x in raw.split(",") if x.strip()]
                d = ask("seconds at each (Enter = wait for Enter each time): ").strip()
                run_sequence(board, head, items, float(d) if d else None)
            elif word == "haircut":
                haircut(board, head)
            elif word == "setup":
                imu_setup(board, head, force_top=True if rest.strip() in ("", "top") else False)
            elif word == "ref":
                if head.axis is None:
                    print("Run 'setup' first.")
                else:
                    imu_setup(board, head)
            elif word == "cal":
                caliper_cal(board)
            elif word == "status":
                board.send("STATUS")
                time.sleep(0.5)
            elif word == "raw":
                board.send(rest)
                time.sleep(0.5)
            elif word in ("help", "?"):
                print(HELP)
            elif word:
                print("unknown command (help)")
        except ValueError as e:
            print(e)
    board.send("STREAM 0")


if __name__ == "__main__":
    main()
