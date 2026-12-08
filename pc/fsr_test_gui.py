"""FSR divider test bench: live plot of the FSR voltages from firmware/fsr_test, logged with the resistor used.

    python fsr_test_gui.py            # pick the ESP32's COM port in the window
    python fsr_test_gui.py --demo     # fake data, no hardware

Each FSR is wired 3.3V -> FSR -> node -> R -> GND (node also to the ADC pin and 100 nF to GND).
From the node voltage V the FSR resistance is  R_fsr = R * (Vcc - V) / V.

Recordings go to pc/fsr_logs/<time>_<test>.csv (header lines start with '#') and one summary row per
channel is appended to pc/fsr_logs/summary.csv, so tests with different resistors can be compared.
"""
import argparse
import csv
import math
import queue
import re
import threading
import time
import tkinter as tk
from datetime import datetime
from pathlib import Path
from tkinter import filedialog, messagebox, ttk

import matplotlib
matplotlib.use("TkAgg")
from matplotlib.backends.backend_tkagg import FigureCanvasTkAgg, NavigationToolbar2Tk  # noqa: E402
from matplotlib.figure import Figure  # noqa: E402

try:
    import serial
    import serial.tools.list_ports
except ImportError:  # only needed for real hardware
    serial = None

LOG_DIR = Path(__file__).resolve().parent / "fsr_logs"
CHANNELS = ["TOUCH1 (IO36)", "TOUCH2 (IO39)", "TOUCH3 (IO34)"]
COLORS = ["#1f77b4", "#ff7f0e", "#2ca02c"]
PRESSED_MV = 200      # 0 V reads as ~142 mV on this board (ADC floor): below this = "not pressed"
SATURATE_MV = 3000    # ADC gets non-linear above ~3.1 V at 11 dB attenuation


def parse_ohms(text):
    """'10k' -> 10000, '4.7k' -> 4700, '1M' -> 1e6, '330' -> 330. Raises ValueError."""
    m = re.fullmatch(r"\s*([0-9]*\.?[0-9]+)\s*([kKmM]?)\s*(?:ohms?|Ω|R)?\s*", text)
    if not m:
        raise ValueError(f"can't read resistor value {text!r} (try 10k, 4.7k, 1M)")
    return float(m.group(1)) * {"": 1, "k": 1e3, "K": 1e3, "m": 1e6, "M": 1e6}[m.group(2)]


def fmt_ohms(r):
    if r is None or not math.isfinite(r):
        return "open"
    for div, unit in ((1e6, "M"), (1e3, "k")):
        if r >= div:
            return f"{r / div:.3g}{unit}"
    return f"{r:.3g}"


def fsr_ohms(v_mv, r_fixed, vcc_mv):
    if v_mv < PRESSED_MV:
        return math.inf
    return r_fixed * max(vcc_mv - v_mv, 0) / v_mv


def percentile(sorted_vals, p):
    if not sorted_vals:
        return math.nan
    k = (len(sorted_vals) - 1) * p / 100
    lo, hi = math.floor(k), math.ceil(k)
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (k - lo)


# ----------------------------------------------------------------------------------------- data sources
class SerialSource:
    def __init__(self, port):
        self.ser = serial.Serial(port, 115200, timeout=0.1)
        self.q = queue.Queue()
        self.alive = True
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()

    def _run(self):
        buf = b""
        while self.alive:
            try:
                buf += self.ser.read(4096)
            except Exception as e:  # unplugged
                self.q.put(("msg", f"serial error: {e}"))
                break
            *lines, buf = buf.split(b"\n")
            for raw in lines:
                line = raw.decode(errors="replace").strip()
                if not line:
                    continue
                if line.startswith("#"):
                    self.q.put(("msg", line))
                    continue
                parts = line.split(",")
                if len(parts) == 4:
                    try:
                        self.q.put(("data", int(parts[0]) / 1000, [int(p) for p in parts[1:]]))
                    except ValueError:
                        pass

    def send(self, cmd):
        try:
            self.ser.write((cmd + "\n").encode())
        except Exception:
            pass

    def close(self):
        self.alive = False
        self.thread.join(timeout=0.5)
        self.ser.close()


class DemoSource:
    """Fake presses: FSR resistance ~ 30k/F (F in N), plus noise, read through a 10k divider."""

    def __init__(self, *_):
        self.q = queue.Queue()
        self.alive = True
        self.rate = 200
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        self.q.put(("msg", "# demo mode: fake data through a 10k resistor"))

    def _run(self):
        import random
        t0 = time.time()
        n = 0
        while self.alive:
            n += 1
            t = n / self.rate
            while time.time() - t0 < t:
                time.sleep(0.002)
            vals = []
            for ch in range(3):
                phase = (t + ch * 1.3) % 4
                force = max(0.0, math.sin(math.pi * phase / 2.5)) * (3 + 3 * ch) if phase < 2.5 else 0
                r_fsr = 30e3 / force if force > 0.05 else 1e9
                v = 3300 * 10e3 / (10e3 + r_fsr) + random.gauss(0, 8)
                vals.append(max(0, int(v)))
            self.q.put(("data", t, vals))

    def send(self, cmd):
        if cmd.startswith("r"):
            self.rate = max(1, int(cmd[1:]))

    def close(self):
        self.alive = False


# ---------------------------------------------------------------------------------------------- the app
class App:
    def __init__(self, root, demo=False):
        self.root = root
        self.demo = demo
        self.source = None
        self.t, self.v = [], [[], [], []]           # live rolling buffer
        self.rec = None                            # list of (t, mv1, mv2, mv3) while recording
        self.rec_t0 = 0.0
        root.title("FSR resistor test")
        root.protocol("WM_DELETE_WINDOW", self.on_close)
        self._build()
        self.refresh_ports()
        self.root.after(40, self.tick)

    # ------------------------------------------------------------------------------------------ layout
    def _build(self):
        pad = dict(padx=4, pady=2)
        top = ttk.Frame(self.root)
        top.pack(fill="x", **pad)
        ttk.Label(top, text="Port").pack(side="left")
        self.port_var = tk.StringVar()
        self.port_box = ttk.Combobox(top, textvariable=self.port_var, width=28, state="readonly")
        self.port_box.pack(side="left", **pad)
        ttk.Button(top, text="↻", width=3, command=self.refresh_ports).pack(side="left")
        self.conn_btn = ttk.Button(top, text="Connect", command=self.toggle_connect)
        self.conn_btn.pack(side="left", **pad)
        ttk.Label(top, text="Rate (Hz)").pack(side="left", padx=(12, 2))
        self.rate_var = tk.StringVar(value="200")
        rate = ttk.Combobox(top, textvariable=self.rate_var, width=5, values=["50", "100", "200", "500", "1000"])
        rate.pack(side="left")
        rate.bind("<<ComboboxSelected>>", lambda e: self.send_rate())
        rate.bind("<Return>", lambda e: self.send_rate())
        ttk.Label(top, text="Vcc (mV)").pack(side="left", padx=(12, 2))
        self.vcc_var = tk.StringVar(value="3300")
        ttk.Entry(top, textvariable=self.vcc_var, width=6).pack(side="left")
        ttk.Label(top, text="Window (s)").pack(side="left", padx=(12, 2))
        self.win_var = tk.StringVar(value="10")
        ttk.Entry(top, textvariable=self.win_var, width=4).pack(side="left")
        self.status = ttk.Label(top, text="not connected", foreground="gray")
        self.status.pack(side="right", **pad)

        chans = ttk.LabelFrame(self.root, text="Channels")
        chans.pack(fill="x", **pad)
        for col, h in enumerate(["Use", "Channel", "Fixed R", "FSR part / note", "Voltage", "FSR resistance"]):
            ttk.Label(chans, text=h, font=("Segoe UI", 9, "bold")).grid(row=0, column=col, sticky="w", **pad)
        self.use_vars, self.r_vars, self.part_vars, self.v_labels, self.rf_labels = [], [], [], [], []
        for i, name in enumerate(CHANNELS):
            use = tk.BooleanVar(value=(i == 0))
            ttk.Checkbutton(chans, variable=use).grid(row=i + 1, column=0, **pad)
            tk.Label(chans, text=name, fg=COLORS[i]).grid(row=i + 1, column=1, sticky="w", **pad)
            r = tk.StringVar(value="10k")
            ttk.Entry(chans, textvariable=r, width=8).grid(row=i + 1, column=2, **pad)
            part = tk.StringVar()
            ttk.Entry(chans, textvariable=part, width=26).grid(row=i + 1, column=3, **pad)
            vl = ttk.Label(chans, text="—", width=10)
            vl.grid(row=i + 1, column=4, sticky="w", **pad)
            rl = ttk.Label(chans, text="—", width=12)
            rl.grid(row=i + 1, column=5, sticky="w", **pad)
            self.use_vars.append(use); self.r_vars.append(r); self.part_vars.append(part)
            self.v_labels.append(vl); self.rf_labels.append(rl)

        test = ttk.LabelFrame(self.root, text="Test")
        test.pack(fill="x", **pad)
        ttk.Label(test, text="Name").grid(row=0, column=0, sticky="w", **pad)
        self.name_var = tk.StringVar(value="press")
        ttk.Entry(test, textvariable=self.name_var, width=20).grid(row=0, column=1, sticky="w", **pad)
        ttk.Label(test, text="Notes").grid(row=0, column=2, sticky="w", **pad)
        self.notes_var = tk.StringVar()
        ttk.Entry(test, textvariable=self.notes_var, width=48).grid(row=0, column=3, sticky="we", **pad)
        test.columnconfigure(3, weight=1)
        btns = ttk.Frame(test)
        btns.grid(row=1, column=0, columnspan=4, sticky="w")
        self.rec_btn = ttk.Button(btns, text="● Start recording", command=self.toggle_record, state="disabled")
        self.rec_btn.pack(side="left", **pad)
        ttk.Button(btns, text="Clear plot", command=self.clear).pack(side="left", **pad)
        ttk.Button(btns, text="Compare saved logs…", command=self.compare).pack(side="left", **pad)
        ttk.Button(btns, text="Open log folder", command=self.open_logs).pack(side="left", **pad)
        self.rec_label = ttk.Label(btns, text="")
        self.rec_label.pack(side="left", padx=10)

        self.fig = Figure(figsize=(9, 5.2), dpi=100, layout="constrained")
        self.ax_v = self.fig.add_subplot(211)
        self.ax_r = self.fig.add_subplot(212, sharex=self.ax_v)
        self.ax_v.set_ylabel("Divider voltage (V)")
        self.ax_v.set_ylim(0, 3.4)
        self.ax_v.axhline(SATURATE_MV / 1000, color="gray", ls=":", lw=1)
        self.ax_v.grid(alpha=0.3)
        self.ax_r.set_ylabel("FSR resistance (Ω)")
        self.ax_r.set_xlabel("Time (s)")
        self.ax_r.set_yscale("log")
        self.ax_r.set_ylim(100, 1e7)
        self.ax_r.grid(alpha=0.3, which="both")
        self.lines_v = [self.ax_v.plot([], [], color=c, lw=1.2, label=n)[0] for c, n in zip(COLORS, CHANNELS)]
        self.lines_r = [self.ax_r.plot([], [], color=c, lw=1.2)[0] for c in COLORS]
        self.ax_v.legend(loc="upper left", fontsize=8)
        self.canvas = FigureCanvasTkAgg(self.fig, master=self.root)
        NavigationToolbar2Tk(self.canvas, self.root, pack_toolbar=True)
        self.canvas.get_tk_widget().pack(fill="both", expand=True)

        res = ttk.LabelFrame(self.root, text="Last recording")
        res.pack(fill="x", **pad)
        self.result = tk.Text(res, height=6, font=("Consolas", 9), wrap="none")
        self.result.pack(fill="x")
        self.result.insert("end", "Record a test to see a summary and a suggested resistor here.\n")

    # ------------------------------------------------------------------------------------ connection
    def refresh_ports(self):
        if self.demo:
            ports = ["DEMO"]
        elif serial is None:
            ports = []
            self.status.config(text="pip install pyserial", foreground="red")
        else:
            ports = [f"{p.device} — {p.description}" for p in serial.tools.list_ports.comports()]
        self.port_box["values"] = ports
        if ports and not self.port_var.get():
            usb = [p for p in ports if any(k in p for k in ("USB", "CP210", "CH340", "CH910", "UART"))]
            self.port_var.set((usb or ports)[0])

    def toggle_connect(self):
        if self.source:
            self.disconnect()
            return
        port = self.port_var.get().split(" — ")[0]
        if not port:
            messagebox.showerror("No port", "Pick the ESP32's port first.")
            return
        try:
            self.source = DemoSource() if self.demo else SerialSource(port)
        except Exception as e:
            messagebox.showerror("Can't open port", str(e))
            return
        self.conn_btn.config(text="Disconnect")
        self.rec_btn.config(state="normal")
        self.status.config(text=f"connected to {port}", foreground="green")
        self.root.after(1500, self.send_rate)   # the ESP32 resets when the port opens

    def disconnect(self):
        if self.rec is not None:
            self.stop_record()
        self.source.close()
        self.source = None
        self.conn_btn.config(text="Connect")
        self.rec_btn.config(state="disabled")
        self.status.config(text="not connected", foreground="gray")

    def send_rate(self):
        if self.source:
            try:
                self.source.send(f"r {int(float(self.rate_var.get()))}")
            except ValueError:
                pass

    # ------------------------------------------------------------------------------------- recording
    def settings(self):
        """Resistor per channel + Vcc, or raise ValueError with a readable message."""
        rs = [parse_ohms(v.get()) for v in self.r_vars]
        vcc = float(self.vcc_var.get())
        return rs, vcc

    def toggle_record(self):
        if self.rec is None:
            try:
                self.settings()
            except ValueError as e:
                messagebox.showerror("Check settings", str(e))
                return
            self.rec = []
            self.rec_t0 = self.t[-1] if self.t else 0.0
            self.rec_start = datetime.now()
            self.rec_btn.config(text="■ Stop & save")
        else:
            self.stop_record()

    def stop_record(self):
        rows, self.rec = self.rec, None
        self.rec_btn.config(text="● Start recording")
        self.rec_label.config(text="")
        if not rows:
            return
        rs, vcc = self.settings()
        used = [i for i in range(3) if self.use_vars[i].get()] or [0, 1, 2]
        LOG_DIR.mkdir(exist_ok=True)
        name = re.sub(r"[^A-Za-z0-9_-]+", "_", self.name_var.get().strip()) or "test"
        stamp = self.rec_start.strftime("%Y%m%d_%H%M%S")
        rtag = "_".join(fmt_ohms(rs[i]) for i in used)
        path = LOG_DIR / f"{stamp}_{name}_R{rtag}.csv"
        with open(path, "w", newline="") as f:
            f.write(f"# test: {self.name_var.get()}\n# notes: {self.notes_var.get()}\n")
            f.write(f"# started: {self.rec_start.isoformat(timespec='seconds')}\n# vcc_mV: {vcc:g}\n")
            for i in used:
                f.write(f"# ch{i + 1} {CHANNELS[i]}: R_fixed_ohm={rs[i]:g} part={self.part_vars[i].get()}\n")
            w = csv.writer(f)
            w.writerow(["t_s"] + [f"v{i + 1}_mV" for i in used] + [f"rfsr{i + 1}_ohm" for i in used])
            for t, mv in rows:
                rf = [fsr_ohms(mv[i], rs[i], vcc) for i in used]
                w.writerow([f"{t:.4f}"] + [mv[i] for i in used] + [f"{r:.0f}" if math.isfinite(r) else "" for r in rf])

        summary_path = LOG_DIR / "summary.csv"
        new = not summary_path.exists()
        lines = [f"Saved {path.name}  ({len(rows)} samples, {rows[-1][0] - rows[0][0]:.1f} s)"]
        with open(summary_path, "a", newline="") as f:
            w = csv.writer(f)
            if new:
                w.writerow(["started", "test", "notes", "channel", "part", "R_fixed_ohm", "v_min_mV", "v_max_mV",
                            "v_mean_pressed_mV", "pressed_frac", "rfsr_p5_ohm", "rfsr_p95_ohm", "suggested_R_ohm",
                            "file"])
            for i in used:
                s = self.summarize([mv[i] for _, mv in rows], rs[i], vcc)
                w.writerow([self.rec_start.isoformat(timespec="seconds"), self.name_var.get(), self.notes_var.get(),
                            CHANNELS[i], self.part_vars[i].get(), f"{rs[i]:g}", s["vmin"], s["vmax"],
                            f"{s['vmean']:.0f}", f"{s['frac']:.2f}", f"{s['rlo']:.0f}", f"{s['rhi']:.0f}",
                            f"{s['sugg']:.0f}", path.name])
                lines.append(self.describe(CHANNELS[i], rs[i], s))
        self.result.delete("1.0", "end")
        self.result.insert("end", "\n".join(lines) + "\n")

    @staticmethod
    def summarize(mvs, r_fixed, vcc):
        pressed = sorted(v for v in mvs if v >= PRESSED_MV)
        rf = sorted(fsr_ohms(v, r_fixed, vcc) for v in pressed)
        s = dict(vmin=min(mvs), vmax=max(mvs), frac=len(pressed) / len(mvs),
                 vmean=sum(pressed) / len(pressed) if pressed else math.nan,
                 rlo=percentile(rf, 5), rhi=percentile(rf, 95))
        # Divider slope dV/dlog(Rfsr) peaks at R = Rfsr, so the geometric mean of the pressed range
        # spreads the light-to-hard presses over the most voltage.
        s["sugg"] = math.sqrt(s["rlo"] * s["rhi"]) if pressed and s["rlo"] > 0 else math.nan
        return s

    @staticmethod
    def describe(name, r_fixed, s):
        txt = (f"{name:14s} R={fmt_ohms(r_fixed):>5s}  V {s['vmin'] / 1000:.2f}–{s['vmax'] / 1000:.2f} V  "
               f"pressed {s['frac'] * 100:.0f}%")
        if s["frac"] == 0:
            return txt + "  -> never above 0.2 V: no press seen, check wiring or use a bigger R"
        txt += f"  FSR {fmt_ohms(s['rlo'])}–{fmt_ohms(s['rhi'])}  suggested R ≈ {fmt_ohms(s['sugg'])}"
        if s["vmax"] >= SATURATE_MV:
            txt += "  [saturates: R too big for hard presses]"
        elif s["vmax"] < 1500:
            txt += "  [uses < half the range: R could be bigger]"
        return txt

    # ----------------------------------------------------------------------------------- live update
    def tick(self):
        got = False
        if self.source:
            try:
                while True:
                    item = self.source.q.get_nowait()
                    if item[0] == "msg":
                        self.status.config(text=item[1].lstrip("# ")[:70])
                        continue
                    _, t, mv = item
                    if self.t and t < self.t[-1] - 1:   # board reset: millis restarted
                        self.clear()
                    self.t.append(t)
                    for i in range(3):
                        self.v[i].append(mv[i])
                    if self.rec is not None:
                        self.rec.append((t - self.rec_t0, mv))
                    got = True
            except queue.Empty:
                pass
        if got:
            self.redraw()
        self.root.after(40, self.tick)

    def redraw(self):
        try:
            win = float(self.win_var.get())
        except ValueError:
            win = 10
        try:
            rs, vcc = self.settings()
        except ValueError:
            rs, vcc = None, 3300
        # keep a bit more than the window in memory
        cut = 0
        while cut < len(self.t) and self.t[cut] < self.t[-1] - max(win, 1) * 1.5:
            cut += 1
        if cut > 2000:
            del self.t[:cut]
            for v in self.v:
                del v[:cut]

        if self.rec is not None and self.rec:   # while recording, show the whole recording
            ts = [t for t, _ in self.rec]
            vs = [[mv[i] for _, mv in self.rec] for i in range(3)]
            x0, x1 = 0, max(ts[-1], win)
            self.rec_label.config(text=f"recording… {ts[-1]:.1f} s, {len(ts)} samples", foreground="red")
        else:
            t_end = self.t[-1]
            i0 = next((k for k, t in enumerate(self.t) if t >= t_end - win), 0)
            ts = [t - t_end for t in self.t[i0:]]
            vs = [v[i0:] for v in self.v]
            x0, x1 = -win, 0
        for i in range(3):
            on = self.use_vars[i].get()
            self.lines_v[i].set_visible(on)
            self.lines_r[i].set_visible(on and rs is not None)
            if not on:
                continue
            self.lines_v[i].set_data(ts, [v / 1000 for v in vs[i]])
            last = vs[i][-1] if vs[i] else 0
            self.v_labels[i].config(text=f"{last / 1000:.3f} V")
            if rs is not None:
                rf = [fsr_ohms(v, rs[i], vcc) for v in vs[i]]
                self.lines_r[i].set_data(ts, [r if math.isfinite(r) else math.nan for r in rf])
                self.rf_labels[i].config(text=fmt_ohms(rf[-1]) if rf else "—")
        self.ax_v.set_xlim(x0, x1)
        self.canvas.draw_idle()

    def clear(self):
        self.t.clear()
        for v in self.v:
            v.clear()
        for ln in self.lines_v + self.lines_r:
            ln.set_data([], [])
        self.canvas.draw_idle()

    # ---------------------------------------------------------------------------------------- extras
    def open_logs(self):
        import os
        LOG_DIR.mkdir(exist_ok=True)
        os.startfile(LOG_DIR) if hasattr(os, "startfile") else messagebox.showinfo("Logs", str(LOG_DIR))

    def compare(self):
        LOG_DIR.mkdir(exist_ok=True)
        paths = filedialog.askopenfilenames(initialdir=LOG_DIR, title="Pick recordings to overlay",
                                            filetypes=[("CSV", "*.csv")])
        paths = [p for p in paths if not p.endswith("summary.csv")]
        if not paths:
            return
        win = tk.Toplevel(self.root)
        win.title("Compare recordings")
        fig = Figure(figsize=(9, 5), dpi=100, layout="constrained")
        ax = fig.add_subplot(111)
        for p in paths:
            meta, header, rows = {}, None, []
            with open(p) as f:
                for line in f:
                    if line.startswith("#"):
                        m = re.match(r"# ch(\d) .*R_fixed_ohm=([0-9.e+]+)", line)
                        if m:
                            meta[m.group(1)] = float(m.group(2))
                    elif header is None:
                        header = line.strip().split(",")
                    else:
                        rows.append(line.strip().split(","))
            for col, h in enumerate(header or []):
                m = re.fullmatch(r"v(\d)_mV", h)
                if m:
                    ch = m.group(1)
                    ax.plot([float(r[0]) for r in rows], [float(r[col]) / 1000 for r in rows], lw=1,
                            label=f"{Path(p).stem[16:]}  ch{ch}  R={fmt_ohms(meta.get(ch))}")
        ax.set_xlabel("Time (s)")
        ax.set_ylabel("Divider voltage (V)")
        ax.set_ylim(0, 3.4)
        ax.grid(alpha=0.3)
        ax.legend(fontsize=8)
        canvas = FigureCanvasTkAgg(fig, master=win)
        NavigationToolbar2Tk(canvas, win, pack_toolbar=True)
        canvas.get_tk_widget().pack(fill="both", expand=True)
        canvas.draw()

    def on_close(self):
        if self.source:
            self.disconnect()
        self.root.destroy()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--demo", action="store_true", help="fake data, no ESP32 needed")
    args = ap.parse_args()
    root = tk.Tk()
    App(root, demo=args.demo)
    root.mainloop()


if __name__ == "__main__":
    main()
