"""The brain of HairBarbot: state machine, calibration, where the cutter is, guard targeting, clipper permit,
coverage tracking, and safety checks. Runs a 50 Hz loop.

The cutter is picked up and placed on the head spot by spot (it doesn't roll). See docs/cutter-tracking.md.

States
  NOT_HOMED -> HOMING -> IDLE (guard homed, sensors not calibrated)
  IDLE/READY -> CALIBRATING -> READY
  READY/DONE -> CUTTING -> DONE
  any -> STOPPED (app STOP, E-stop, board fault, lost connection) -> reset -> READY / IDLE

Every loop while CUTTING:
  1. force pads: is the cutter sitting flat on the head (both pads pressed)?
  2. where is it: ArUco tags seen by the camera if visible now, otherwise the IMU (corrected by earlier tag
     sightings) -> spot on the head (yaw, pitch)               [cutter_tracking.py]
  3. look up the hair length the chosen style wants there -> send that guard length to the board
     (when the cutter is lifted the guard keeps its length: the screw drive is slow, ~5 mm/s)
  4. allow the clipper ONLY if: trigger held, sensors OK, cutter seated, tags and IMU agree, not near the
     face/ears, and the guard is already at the right length for this spot
  5. while the clipper runs on a seated cutter, mark the area under it as cut -> coverage map for the app
"""
import collections
import math
import threading
import time
import traceback

import numpy as np

import config
import orientation
from cutter_tracking import CutterFusion
from orientation import SurfaceLocator, calibrate, direction, in_cut_zone, max_pitch, measured_vector
from styles import STYLES, guard_length, region_name, validate_lengths

# coverage grid: same layout as styles.preview_grid (pitch rows 0..110 step 5, yaw cols -180..180 step 10)
GRID_YAW = list(range(-180, 181, 10))
GRID_PITCH = list(range(0, 111, 5))

HINTS = {
    "trigger": "Hold the trigger to cut.",
    "zone": "Too close to the face or ears. Trim there by hand.",
    "guard": "Hold still: the guard is adjusting to this spot.",
    "contact": "Place the cutter flat on your head so both pads touch.",
    "unsure": "Hold still: the camera and the cutter's sensor disagree about where it is.",
    "sensors": "Can't tell where the cutter is. Check the orientation sensor.",
    "estop": "E-stop is pressed.",
    "camera": "Face the camera so it can see where your head is.",
}


class ControllerError(Exception):
    pass


class Controller:
    CAMERA_LOST_S = 1.0                     # face out of view this long while cutting -> clipper pauses

    def __init__(self, link, sim=False, profile=None, camera=None, bench=False):
        orientation.reset_zones()
        # Bench mode (no IMU yet): the operator picks the spot in the dashboard instead of the sensors
        # finding it. The real guard, force pads and permit all run as normal.
        self.bench = bench
        self.bench_spot = None              # (yaw, pitch) picked in the dashboard
        self.bench_pads = False             # True: treat both pads as pressed (pads not wired)
        self.profile = profile              # head shape: average, measured, or a 3D scan (vision/head_profile.py)
        self.locator = SurfaceLocator(profile)
        self.fusion = CutterFusion(self.locator)   # IMU + ArUco tag sightings
        self.ts = float(getattr(link, "speedup", 1.0)) if sim else 1.0   # simulation runs the fake user faster
        self.loc_source = None              # "tags" | "imu" | None
        self._last_sight_t = 0.0
        self._pads = [False, False]         # each force pad pressed (with hysteresis)
        self.seated = False                 # both pads pressed
        self._seated_since = None
        self.camera = camera                # CameraHead / SimCameraHead, or None
        self.R_cam0 = None                  # head -> camera rotation at calibration
        self._M_eff = None
        self.forehead_pitch = None
        self.link = link
        self.sim = sim
        self.state = "NOT_HOMED"
        self.message = "Press Home to get the guard ready."
        self.busy = False
        self.M = None                       # calibration rotation (head sensor -> head)
        self.calib_err = None
        self.calib_pairs = {}               # pose index -> (v, n)
        self.recent_v = collections.deque(maxlen=15)
        self.lengths = None
        self.fade_to = None
        self.style_key = None
        self.loc = None                     # (yaw, pitch) or None
        self.target = config.GUARD_MAX
        self.block = None                   # why the clipper is not allowed right now
        self.placements = 0                 # times the cutter was put down on the head this session
        self.cut_time = 0.0                 # seconds the clipper ran this session
        self.started_at = None
        self.finished_at = None
        self.events = collections.deque(maxlen=60)
        self._clip_bad_since = None
        self._last_zone_log = 0.0
        # coverage
        self._cells = [(p, y) for p in GRID_PITCH for y in GRID_YAW]
        self._cell_dir = np.array([direction(y, p) for p, y in self._cells])
        self._cuttable = np.array([p <= max_pitch(y) for p, y in self._cells])
        self._dwell = np.zeros(len(self._cells))
        threading.Thread(target=self._loop, daemon=True).start()

    # ------------------------------------------------------------ helpers
    def _log(self, text, kind="info"):
        self.events.append({"t": time.time(), "text": text, "kind": kind})

    def _require(self, *states):
        if self.state not in states:
            raise ControllerError(f"Not allowed while {self.state.replace('_', ' ').lower()}.")

    def _bg(self, fn):
        if self.busy:
            raise ControllerError("Busy, try again in a moment.")
        self.busy = True

        def run():
            try:
                fn()
            except Exception as e:
                traceback.print_exc()
                self.stop(f"Software error: {e}")
            finally:
                self.busy = False
        threading.Thread(target=run, daemon=True).start()

    # ------------------------------------------------------------ homing
    def home(self):
        self._require("NOT_HOMED", "IDLE", "READY", "DONE")

        def run():
            self.state, self.message = "HOMING", "Homing the guard..."
            self.link.home()
            ok = self.link.wait_done(40)
            t_end = time.time() + 1.0          # DONE arrives before the next status line says "homed"
            while ok and not self.link.get_status()["homed"] and time.time() < t_end:
                time.sleep(0.02)
            if not ok or not self.link.get_status()["homed"]:
                self.stop(f"Homing failed: {self.link.last_fault or self.link.last_error or 'timeout'}")
                return
            self._log("Guard homed")
            if self.M is not None:
                self.state, self.message = "READY", "Ready. Choose a haircut."
            else:
                self.state, self.message = "IDLE", "Put on the headband, then calibrate."
        self._bg(run)

    # ------------------------------------------------------------ calibration
    def calib_start(self):
        self._require("IDLE", "READY", "DONE")
        self.calib_pairs = {}
        self.state = "CALIBRATING"
        self.message = ("Hold the device flat on each spot and press Record."
                        + (" Keep your face toward the camera." if self.camera else ""))
        self._log("Calibration started")

    def calib_record(self, i):
        self._require("CALIBRATING")
        if not 0 <= i < len(config.CALIB_POSES):
            raise ControllerError("Unknown calibration spot.")
        name, yaw, pitch = config.CALIB_POSES[i]
        if self.sim:
            self.link.sim_place(yaw, pitch)
            time.sleep(0.4)                         # let a few readings arrive at the new spot
        st = self.link.get_status()
        if not st["imu_ok"]:
            raise ControllerError("The orientation sensor must be working to calibrate.")
        if len(self.recent_v) < 5:
            raise ControllerError("No sensor readings yet. Wait a second and try again.")
        if not self.seated:
            raise ControllerError("Press the cutter flat on that spot so both pads touch, then Record.")
        R_cam = None
        if self.camera is not None:
            R_cam, age = self.camera.pose()
            if R_cam is None or age > 0.5:
                raise ControllerError("The camera can't see your face. Face the camera and try again.")
        v = np.mean(list(self.recent_v)[-10:], axis=0)
        v /= np.linalg.norm(v)
        # target: the direction the device points when held flat on that spot of THIS head shape
        self.calib_pairs[i] = (v, self.locator.normal(yaw, pitch), R_cam)
        self.message = f"Recorded: {name}. {len(self.calib_pairs)} of {len(config.CALIB_POSES)} spots."

    def calib_finish(self):
        self._require("CALIBRATING")
        pairs = list(self.calib_pairs.values())
        R0 = pairs[0][2] if pairs and pairs[0][2] is not None else None
        if R0 is not None:
            # the head may have moved between spots: express every target in the head pose of the first spot
            pairs = [(v, R0.T @ Rc @ n) for v, n, Rc in pairs]
        else:
            pairs = [(v, n) for v, n, _ in pairs]
        try:
            M, err = calibrate(pairs)
        except ValueError as e:
            raise ControllerError(str(e))
        if err > config.CALIB_MAX_ERROR_DEG:
            raise ControllerError(f"Spots disagree by {err:.0f} degrees. Re-record them, holding the clipper "
                                  "straight at the head and keeping the head still.")
        self.M, self.calib_err, self.R_cam0 = M, err, R0
        self.fusion.reset()
        self.state = "READY"
        self.message = f"Calibrated (accuracy about {err:.0f}°). Choose a haircut."
        self._log(f"Calibrated, worst spot off by {err:.1f}°", "ok")
        self._apply_forehead()

    def calib_default(self):
        """Simulation only: use the simulator's true mounting instead of touching spots."""
        if self.bench:
            self._require("IDLE", "READY", "DONE", "CALIBRATING")
            self.M, self.calib_err, self.R_cam0 = np.eye(3), None, None
            self.fusion.reset()
            self.state, self.message = "READY", "Bench mode: no calibration needed. Choose a haircut, then pick a spot."
            self._log("Bench mode: calibration skipped")
            return
        if not self.sim:
            raise ControllerError("Only available in simulation.")
        self._require("IDLE", "READY", "DONE", "CALIBRATING")
        self.M, self.calib_err = self.link.world_to_head(), 0.0
        self.R_cam0 = self.camera.pose()[0] if self.camera is not None else None
        self.fusion.reset()
        self.state, self.message = "READY", "Calibrated (simulation). Choose a haircut."
        self._log("Simulated calibration loaded")

    def _apply_forehead(self):
        """Use the camera's view of this person's forehead for the front no-cut line."""
        fp = self.camera.forehead_pitch() if self.camera is not None else None
        if fp is None:
            return
        self.forehead_pitch = orientation.set_forehead_limit(fp - 3.0)     # stay 3 deg above the face mesh top
        self._cuttable = np.array([p <= max_pitch(y) for p, y in self._cells])
        self._log(f"Front no-cut line set from your forehead: {self.forehead_pitch:.0f}° from the crown")

    def _room_to_head(self, now):
        """Calibration, corrected for head turns seen by the camera since calibration."""
        if self.M is None:
            return None
        if self.camera is None or self.R_cam0 is None:
            return self.M
        R, age = self.camera.pose()
        if R is not None and age < 0.3:
            self._M_eff = R.T @ self.R_cam0 @ self.M
            self._camera_lost_since = None
        else:
            self._camera_lost_since = getattr(self, "_camera_lost_since", None) or now
        return self._M_eff if self._M_eff is not None else self.M

    # ------------------------------------------------------------ tag sightings from outside (iPhone app)
    def _with_guard(self, point, axis):
        """Tags sit on fixed parts; the scalp face moves out with the guard. A sighting gives where the scalp
        face would be at TAG_REF_GUARD_MM: move it along the cutter's axis by the guard length the board
        reports now."""
        a = np.asarray(axis, float)
        a = a / (np.linalg.norm(a) or 1.0)
        return np.asarray(point, float) + a * (self.link.get_status()["guard"] - config.TAG_REF_GUARD_MM)

    def add_sighting(self, point, axis, age=0.0, source="iphone", n_tags=1):
        """Where a camera saw the cutter's tags: the scalp-face center AT THE REFERENCE GUARD LENGTH
        (config.TAG_REF_GUARD_MM, mm) and the into-scalp direction, in HairBarbot head axes (x nose, y client's
        left, z up, origin head center). age = seconds since the picture. The guard offset is added here."""
        return self.fusion.add_sighting(self._with_guard(point, axis), axis,
                                        time.time() - max(0.0, float(age)), source, n_tags)

    # ------------------------------------------------------------ session
    def start(self, lengths, fade_to=None, style=None):
        self._require("READY", "DONE")
        self.lengths = validate_lengths(lengths)
        self.fade_to = None if fade_to in (None, "", False) else float(fade_to)
        self.style_key = style if style in STYLES else None
        self._dwell[:] = 0.0
        self.placements = 0
        self.cut_time = 0.0
        self.started_at, self.finished_at = time.time(), None
        self.link.vacuum(True)
        self.state = "CUTTING"
        self.message = HINTS["trigger"]
        name = STYLES[self.style_key]["name"] if self.style_key else "Custom"
        self._log(f"Haircut started: {name}", "ok")
        if self.sim:
            self.link.sim_auto(True)

    def finish(self, reason="Haircut finished"):
        self._require("CUTTING")
        self.state = "DONE"
        self.finished_at = time.time()
        self.link.permit(False)
        self.link.vacuum(False)
        self.message = "All done!"
        self._log(reason, "ok")
        if self.sim:
            self.link.sim_auto(False)

    def stop(self, reason="Stopped from the app"):
        self.link.stop()
        if self.sim:
            self.link.sim_auto(False)
        if self.state != "STOPPED":
            self._before_stop = self.state
            self.state = "STOPPED"
            self.message = reason
            self._log(f"STOP: {reason}", "error")

    def reset(self):
        self._require("STOPPED")
        self.link.reset()
        time.sleep(0.2)
        st = self.link.get_status()
        if st["state"] == 4:
            raise ControllerError("Still in fault. Is the E-stop released?")
        if not st["homed"]:
            self.state, self.message = "NOT_HOMED", "Press Home."
        elif self.M is None:
            self.state, self.message = "IDLE", "Calibrate the sensors."
        else:
            self.state, self.message = "READY", "Reset. Start the haircut again when ready."
        self._log("Reset after stop")

    # ------------------------------------------------------------ 50 Hz loop
    def _loop(self):
        period = 1.0 / config.LOOP_HZ
        last = time.time()
        while True:
            time.sleep(period)
            now = time.time()
            dt = now - last
            last = now
            try:
                self._tick(now, dt)
            except Exception:
                traceback.print_exc()

    def set_bench_spot(self, yaw=None, pitch=None, pads=None):
        """Bench mode only: pretend the cutter is at this spot (None = lifted off the head)."""
        if not self.bench:
            raise ControllerError("Only available in bench mode (python app.py --port ... --bench).")
        if pads is not None:
            self.bench_pads = bool(pads)
            self._log("Bench: pads " + ("pretend pressed" if self.bench_pads else "read from the sensors"))
        if yaw is None and pitch is None:
            if pads is None:
                self.bench_spot = None
            return
        yaw, pitch = float(yaw), float(pitch)
        if not (-180.0 <= yaw <= 180.0 and 0.0 <= pitch <= 130.0):
            raise ControllerError("Spot out of range.")
        self.bench_spot = (yaw, pitch)
        self._log(f"Bench: cutter at the {region_name(yaw, pitch)}")

    def _update_pads(self, fsr, now):
        if self.bench and self.bench_pads:
            fsr = (4095, 4095)
        for k in range(2):
            v = fsr[k]
            if self._pads[k] and v < config.FSR_OFF:
                self._pads[k] = False
            elif not self._pads[k] and v > config.FSR_ON:
                self._pads[k] = True
        seated = all(self._pads)
        if seated and not self.seated:
            self._seated_since = now
            if self.state == "CUTTING":
                self.placements += 1
        if not seated:
            self._seated_since = None
        self.seated = seated

    def _tick(self, now, dt):
        st = self.link.get_status()
        imu_ok = st["imu_ok"]
        if imu_ok:
            self.recent_v.append(measured_vector(st["q"]))
        self._update_pads(st["fsr"], now)
        settled = self.seated and (now - self._seated_since) * self.ts >= config.CONTACT_SETTLE_S
        # camera sightings of the cutter's tags
        if self.camera is not None and hasattr(self.camera, "sighting"):
            sg = self.camera.sighting()
            if sg is not None and sg[0] > self._last_sight_t:
                self._last_sight_t = sg[0]
                self.fusion.add_sighting(self._with_guard(sg[1], sg[2]), sg[2], sg[0], "camera", sg[3])
        M = self._room_to_head(now)
        n_imu = M @ measured_vector(st["q"]) if (imu_ok and M is not None) else None
        up = M @ np.array([0.0, 0.0, 1.0]) if M is not None else None      # room vertical, head axes
        if self.bench:
            loc, self.loc_source, disagree = self.bench_spot, ("picked" if self.bench_spot else None), None
        else:
            loc, self.loc_source, disagree = self.fusion.locate(n_imu, self.seated, now, up)
        self.loc = loc
        camera_lost = (self.camera is not None and self.R_cam0 is not None
                       and getattr(self, "_camera_lost_since", None) is not None
                       and now - self._camera_lost_since > self.CAMERA_LOST_S)

        cutting = self.state == "CUTTING"
        if cutting and self.loc and self.seated:
            self.target = guard_length(self.loc[0], self.loc[1], self.lengths, self.fade_to)
        elif not cutting:
            self.target = config.GUARD_MAX         # idle: longest guard = safest
        # (cutting but lifted: keep the last length; the next spot is usually next to this one)
        if st["homed"] and self.state != "STOPPED":
            self.link.guard(self.target)

        # ---- may the clipper run?
        self.block = None
        if cutting:
            if not st["estop_ok"]:
                self.block = "estop"
            elif not self.loc:
                self.block = "sensors"
            elif not settled:
                self.block = "contact"
            elif camera_lost and self.loc_source != "tags":
                self.block = "camera"
            elif disagree is not None and disagree > config.LOC_DISAGREE_DEG and self.fusion.trusted():
                self.block = "unsure"
            elif not in_cut_zone(*self.loc):
                self.block = "zone"
            elif abs(st["guard"] - self.target) > config.GUARD_TOL:
                self.block = "guard"
            elif not st["trigger"]:
                self.block = "trigger"
        allowed = cutting and self.block is None
        self.link.permit(allowed)

        # ---- safety: things that STOP the session
        if self.state in ("CUTTING", "CALIBRATING", "HOMING") and st["age"] > config.STATUS_STALE_S:
            self.stop("Lost contact with the HairBarbot board.")
            return
        if self.state in ("CUTTING", "CALIBRATING", "READY") and st["state"] == 4:
            self.stop(f"Board fault: {self.link.last_fault}")
            return
        if st["clipper"] and not allowed and not st["permit"]:
            self._clip_bad_since = self._clip_bad_since or now
            if now - self._clip_bad_since > config.UNEXPECTED_CLIP_S:
                self.stop("Clipper was on without permission.")
                return
        else:
            self._clip_bad_since = None

        # ---- messages + coverage
        if cutting:
            if self.block == "zone" and now - self._last_zone_log > 4:
                self._log("Clipper paused near the face/ears")
                self._last_zone_log = now
            if st["clipper"] and self.loc:
                self.message = f"Cutting the {region_name(*self.loc)} at {st['guard']:.0f} mm."
                if self.seated:
                    self.cut_time += dt * self.ts
                    n = direction(*self.loc)
                    near = self._cell_dir @ n > math.cos(math.radians(config.COVER_RADIUS_DEG))
                    self._dwell[near] += dt * self.ts
            else:
                self.message = HINTS.get(self.block, "Hold the trigger to cut.")
            if self.coverage_pct() >= config.COVER_DONE:
                self.finish("Whole head covered. Haircut finished!")

    # ------------------------------------------------------------ coverage
    def _done_mask(self):
        return self._dwell >= config.COVER_DWELL_S

    def coverage_pct(self):
        return float(np.sum(self._done_mask() & self._cuttable) / np.sum(self._cuttable))

    def coverage(self):
        done = self._done_mask()
        rows = []
        k = 0
        for p in GRID_PITCH:
            row = []
            for y in GRID_YAW:
                row.append((1 if done[k] else 0) if self._cuttable[k] else None)
                k += 1
            rows.append(row)
        regions = {}
        for (p, y), d, c in zip(self._cells, done, self._cuttable):
            if not c:
                continue
            r = region_name(y, p)
            a, b = regions.get(r, (0, 0))
            regions[r] = (a + int(d), b + 1)
        reg = {r: round(a / b, 3) for r, (a, b) in regions.items()}
        todo = [r for r, v in sorted(reg.items(), key=lambda kv: kv[1]) if v < 0.9]
        return {"pct": round(self.coverage_pct(), 3), "rows": rows, "yaw_step": 10, "pitch_step": 5,
                "regions": reg, "todo": todo}

    # ------------------------------------------------------------ status for the apps
    def status(self):
        st = self.link.get_status()
        loc = self.loc
        now = time.time()
        tags = self.fusion.info(now)
        hint = HINTS.get(self.block)
        if (self.state == "CUTTING" and self.block is None and self.camera is not None
                and tags["last_seen_s"] is not None and tags["last_seen_s"] > config.IMU_ONLY_WARN_S):
            hint = "Tip: let the camera see the cutter now and then, so it stays accurate."
        live = {"need_guard": round(self.target, 1) if self.state == "CUTTING" and loc else None,
                "guard_err": round(st["guard"] - self.target, 2), "block": self.block, "hint": hint,
                "seated": self.seated, "pads": list(self._pads), "fsr": list(st["fsr"]), "fsr_on": config.FSR_ON,
                "placements": self.placements, "cut_time": round(self.cut_time, 1),
                "source": self.loc_source, "tags": tags, "elapsed": None}
        if self.started_at:
            live["elapsed"] = round((self.finished_at or time.time()) - self.started_at, 1)
        return {
            "state": self.state,
            "message": self.message,
            "busy": self.busy,
            "sim": self.sim,
            "bench": {"on": self.bench, "pads": self.bench_pads,
                      "spot": list(self.bench_spot) if self.bench_spot else None} if self.bench else None,
            "machine": {k: v for k, v in st.items()},
            "fault": self.link.last_fault,
            "location": ({"yaw": round(float(loc[0]), 1), "pitch": round(float(loc[1]), 1),
                          "region": region_name(*loc), "in_zone": bool(in_cut_zone(*loc))} if loc else None),
            "live": live,
            "coverage": self.coverage(),
            "head": ({"label": self.profile.label, "circumference": round(self.profile.circumference),
                      "scan": self.profile.grid is not None} if self.profile else None),
            "camera": dict(self.camera.info(), active=self.R_cam0 is not None,
                           forehead_limit=self.forehead_pitch) if self.camera else {"enabled": False},
            "calibration": {"poses": [p[0] for p in config.CALIB_POSES], "recorded": sorted(self.calib_pairs),
                            "calibrated": self.M is not None,
                            "error_deg": None if self.calib_err is None else round(self.calib_err, 1)},
            "lengths": self.lengths,
            "fade_to": self.fade_to,
            "style": self.style_key,
            "events": list(self.events)[-25:],
            "server_time": time.time(),
        }
