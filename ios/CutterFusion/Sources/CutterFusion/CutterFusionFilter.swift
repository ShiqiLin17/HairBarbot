//
//  CutterFusionFilter.swift
//  CutterFusion
//
//  Error-state Kalman filter that fuses the cutter IMU (BNO055, ~100 Hz over Bluetooth) with the
//  AprilTag poses (≤ 30 Hz, from the phone camera). Runs in the real camera frame C (Frames.swift).
//
//  Nominal state: p (IMU position in C), v (its velocity), A (IMU world N → C), b (accel bias, IMU
//  axes). Error state (12): δp, δv, δθ (A_true = Exp(δθ)·A), δb.
//
//  - Each IMU sample: the chip's linear acceleration (gravity already removed), minus the bias,
//    turned into C with A·Q, is integrated into v and p. Velocity decays slowly (hands don't coast).
//  - Still (low turn rate and acceleration for 0.1 s): velocity = 0 (zero-velocity update).
//  - Each tag pose: position + orientation update. The IMU sits off the cutter origin (lever arm).
//  - Orientation is always A·Q·Bm: smooth at 100 Hz, anchored by tags.
//  - Force pads pressed (ContactMeasurement): each pressed pad lies on the head's surface, given
//    as a plane (nearest surface point + outward normal, camera frame). One number per pad: its
//    distance along the normal = 0. One pad fixes the distance to the head; three pads also fix the
//    tilt against the head. Turning around the normal is left to the IMU and tags.
//
//  Tag poses arrive later than the IMU samples around them (detection takes 10–30 ms), and IMU
//  samples arrive late too (Bluetooth). Every input is kept for `window` seconds with the state after
//  it; an input older than the newest one rewinds to its time and replays everything after it.
//

import Foundation
import simd

public struct IMUSample: Sendable {
    /// Phone time of the reading (seconds, ARFrame clock).
    public var time: Double
    /// The chip's orientation quaternion, as sent.
    public var q: Quat
    /// Linear acceleration (gravity removed by the chip), m/s², IMU axes.
    public var linearAcceleration: Vec3
    /// Acceleration including gravity, m/s², IMU axes.
    public var acceleration: Vec3
    /// Turn rate, rad/s, IMU axes.
    public var gyro: Vec3
    /// Calibration status byte (bits 7-6 system, 5-4 gyro, 3-2 accel, 1-0 mag).
    public var calibration: UInt8

    public init(time: Double, q: Quat, linearAcceleration: Vec3, acceleration: Vec3, gyro: Vec3,
                calibration: UInt8) {
        self.time = time
        self.q = q
        self.linearAcceleration = linearAcceleration
        self.acceleration = acceleration
        self.gyro = gyro
        self.calibration = calibration
    }

    /// From the raw integers of an IM line (BNO055 units), with the phone time already mapped.
    public init(time: Double, rawQ: [Int], rawAcc: [Int], rawLinear: [Int], rawGyro: [Int], calibration: UInt8) {
        let q = Quat(ix: Double(rawQ[1]), iy: Double(rawQ[2]), iz: Double(rawQ[3]), r: Double(rawQ[0])) / 16384
        let qn = simd_length(q.vector) > 0.5 ? simd_normalize(q) : Quat(ix: 0, iy: 0, iz: 0, r: 1)
        self.init(time: time, q: qn,
                  linearAcceleration: Vec3(rawLinear.map { Double($0) / 100 }),
                  acceleration: Vec3(rawAcc.map { Double($0) / 100 }),
                  gyro: Vec3(rawGyro.map { Double($0) / 16 * .pi / 180 }),
                  calibration: calibration)
    }
}

/// One cutter pose from the AprilTags.
public struct TagMeasurement: Sendable {
    public var time: Double
    /// Cutter → camera rotation, real camera frame (OpenCV convention).
    public var rotation: Mat3
    /// Cutter origin in the camera, meters.
    public var origin: Vec3
    public var tagsUsed: Int
    public var rmsPx: Double
    public var ambiguous: Bool

    public init(time: Double, rotation: Mat3, origin: Vec3, tagsUsed: Int, rmsPx: Double, ambiguous: Bool) {
        self.time = time
        self.rotation = rotation
        self.origin = origin
        self.tagsUsed = tagsUsed
        self.rmsPx = rmsPx
        self.ambiguous = ambiguous
    }
}

/// One pressed force pad: the pad's point on the cutter and the head surface under it.
public struct ContactPad: Sendable {
    /// Which pad (the session's numbering, for logs).
    public var id: Int
    /// The pad's contact point in the cutter body frame (m), with the guard at its current length.
    public var padInBody: Vec3
    /// Nearest point of the head surface to the pad, camera frame C (m).
    public var surfacePoint: Vec3
    /// The head surface's outward unit normal there, camera frame C.
    public var normal: Vec3

    public init(id: Int, padInBody: Vec3, surfacePoint: Vec3, normal: Vec3) {
        self.id = id
        self.padInBody = padInBody
        self.surfacePoint = surfacePoint
        self.normal = simd_normalize(normal)
    }
}

/// The force pads that were pressed at one moment (only pressed pads are listed).
public struct ContactMeasurement: Sendable {
    public var time: Double
    public var pads: [ContactPad]

    public init(time: Double, pads: [ContactPad]) {
        self.time = time
        self.pads = pads
    }
}

/// How far each pressed pad was from the head surface BEFORE the contact update (+ = outside):
/// the tags + IMU error at that moment, the honest number for the touch test.
public struct ContactInnovation: Sendable {
    public var time: Double
    /// (pad id, signed distance in mm) for each pressed pad.
    public var distancesMm: [(id: Int, mm: Double)]
    public var accepted: Bool
}

/// Tunable numbers. Defaults are first guesses; tune them with recorded sessions (FusionReplay).
public struct FusionConfig: Sendable {
    /// IMU position in the cutter body frame (m). CAD: the IMU board at about (−37.5, 91.2, 51.3) mm.
    public var imuInBody = Vec3(-0.0375, 0.0912, 0.0513)
    /// Point whose uncertainty is reported (the middle of the guard), body frame (m).
    public var guardInBody = Vec3(0, -0.0826, 0)

    // Process noise
    /// Acceleration white noise, m/s²/√Hz.
    public var accelNoise = 0.05
    /// Accel bias random walk, m/s²/√s. Large-ish: it also stands in for tilt leakage of gravity.
    public var biasWalk = 0.05
    /// Initial accel bias σ, m/s².
    public var biasInitial = 0.15
    /// Random walk of the IMU-world → camera alignment A, rad/√s (heading drift, stand bumps).
    public var alignWalk: Double = 0.3 * .pi / 180
    /// Velocity decay time constant, s (infinity = off). Off by default: it damps real motion too, and
    /// only slightly limits bias drift (0.1 m/s² for 1 s: 5 cm → 3.7 cm at τ = 1 s). Tune with recordings.
    public var velocityTau = Double.infinity

    // Tag measurement noise (one tag / two or more tags), at 0.4 m from the camera
    public var tagLateral1 = 0.002, tagLateral2 = 0.001        // m
    public var tagDepth1 = 0.008, tagDepth2 = 0.003            // m, along the camera's view
    public var tagRot1: Double = 1.5 * .pi / 180, tagRot2: Double = 0.5 * .pi / 180
    /// Mahalanobis distance² above which a tag pose is rejected (6 dof).
    public var gate = 60.0
    /// Rejected this many times in a row: start again from the tag pose.
    public var maxRejects = 4

    // Zero-velocity update
    public var stillGyro: Double = 4 * .pi / 180          // rad/s
    public var stillAccel = 0.25                   // m/s²
    public var stillTime = 0.1                     // s
    public var zuptSigma = 0.005                   // m/s

    // Force-pad contact
    /// Use pressed force pads at all (off: contacts are only logged, for A/B tests).
    public var useContact = true
    /// How far a pressed pad may really be from the model surface (m): hair, head-model fit error,
    /// head pose error. Smaller = the cutter snaps onto the head model harder.
    public var contactSigma = 0.004
    /// Distance from the pad to the head surface while pressed (m). 0: the pads press the scalp
    /// through the hair. Raise it if logs show a steady offset.
    public var contactTarget = 0.0
    /// A pad farther than this from the surface (either way) is ignored: the head or the cutter
    /// estimate is off, not something contact should fix.
    public var contactMaxDistance = 0.02
    /// Mahalanobis distance² above which a whole contact update is rejected.
    public var contactGate = 25.0

    /// An IMU gap longer than this is not integrated (the link dropped); uncertainty grows instead.
    public var maxIntegrateGap = 0.1
    /// No IMU sample for this long: the IMU counts as gone.
    public var imuTimeout = 0.25
    /// How much history is kept for late inputs, s.
    public var window = 1.0

    public init() {}
}

/// The filter's answer for one moment.
public struct FusedPose: Sendable {
    /// Cutter → camera rotation and cutter origin, real camera frame.
    public var rotation: Mat3
    public var origin: Vec3
    /// Uncertainty of the guard's position (3-D rms, m) and of the orientation (rms, degrees).
    public var sigmaPosition: Double
    public var sigmaRotationDeg: Double
    /// Seconds since the last tag pose that was used.
    public var sinceTag: Double
}

/// Statistics of the latest tag update (how far the tag pose was from the prediction).
public struct TagInnovation: Sendable {
    public var time: Double
    public var positionMm: Double
    public var rotationDeg: Double
    /// How long there had been no tag pose before this one.
    public var gap: Double
    public var accepted: Bool
}

public final class CutterFusionFilter {
    public var config: FusionConfig
    public var mount: MountCalibration

    public private(set) var lastInnovation: TagInnovation?
    /// Tag poses rejected by the gate, and restarts from a tag pose after repeated rejections.
    /// (Counted as processed, so a replayed input can count twice; fine for a HUD.)
    public private(set) var rejectedTags = 0
    public private(set) var restarts = 0
    /// Innovation of the first tag pose after a gap of ≥ 0.25 s: the coasting error.
    public private(set) var lastReacquire: TagInnovation?
    /// The latest contact (force pads) update, with each pad's distance before it.
    public private(set) var lastContactInnovation: ContactInnovation?

    private struct Core {
        var p: Vec3
        var v: Vec3
        var a: Mat3          // A: N → C
        var b: Vec3
        var cov: Mat         // 12×12
        var time: Double
        var lastTagTime: Double
        var rejects = 0
    }

    private struct State {
        var core: Core?
        var lastIMU: IMUSample?
        var stillSince: Double?
    }

    private enum Event {
        case imu(IMUSample)
        case tag(TagMeasurement)
        case contact(ContactMeasurement)
        var time: Double {
            switch self {
            case .imu(let s): s.time
            case .tag(let t): t.time
            case .contact(let c): c.time
            }
        }
    }

    private var base = State()
    private var events: [Event] = []
    private var states: [State] = []   // states[i] = after events[i]

    public init(config: FusionConfig = FusionConfig(), mount: MountCalibration) {
        self.config = config
        self.mount = mount
    }

    public func reset() {
        base = State()
        events.removeAll()
        states.removeAll()
        lastInnovation = nil
        lastContactInnovation = nil
    }

    // MARK: Inputs

    public func addIMU(_ sample: IMUSample) { insert(.imu(sample)) }
    public func addTag(_ tag: TagMeasurement) { insert(.tag(tag)) }
    /// Pressed force pads (skip the call when none is pressed). Ignored before the first tag pose.
    public func addContact(_ contact: ContactMeasurement) {
        guard !contact.pads.isEmpty else { return }
        insert(.contact(contact))
    }

    private func insert(_ event: Event) {
        let t = event.time
        if let first = events.first, t < first.time { return }   // older than the history: drop
        var index = events.count
        while index > 0 && events[index - 1].time > t { index -= 1 }
        events.insert(event, at: index)
        states.removeSubrange(index...)
        var state = index > 0 ? states[index - 1] : base
        for i in index..<events.count {
            process(events[i], &state)
            states.append(state)
        }
        trim()
    }

    private func trim() {
        guard let newest = events.last?.time else { return }
        var drop = 0
        while drop < events.count - 1 && events[drop].time < newest - config.window { drop += 1 }
        if drop > 0 {
            base = states[drop - 1]
            events.removeFirst(drop)
            states.removeFirst(drop)
        }
    }

    // MARK: Output

    /// The newest time the filter knows about.
    public var newestTime: Double? { events.last?.time }

    /// Whether IMU samples are arriving (as of phone time `now`).
    public func imuAlive(at now: Double) -> Bool {
        guard let s = (states.last ?? base).lastIMU else { return false }
        return now - s.time < config.imuTimeout
    }

    /// Whether the filter has started (it needs one tag pose with IMU data).
    public var isRunning: Bool { (states.last ?? base).core != nil }

    /// The pose at phone time `t` (nil before the first tag pose, or if the IMU is gone).
    public func estimate(at t: Double) -> FusedPose? {
        // the state after the last input at or before t (or the oldest one kept, if t is older)
        var state = base
        var found = false
        for (i, e) in events.enumerated() {
            if e.time > t { break }
            state = states[i]
            found = true
        }
        if !found, base.core == nil, let first = states.first { state = first }
        guard var core = state.core, let imu = state.lastIMU else { return nil }
        if t - imu.time > config.imuTimeout { return nil }
        let dt = t - core.time
        if dt > 0 { core.p += core.v * min(dt, 0.05) }   // short constant-velocity step to t
        return output(core, imu: imu, at: t)
    }

    /// Newest velocity (m/s, C) and accel bias estimate (m/s², IMU axes), for the HUD and tests.
    public var velocity: Vec3? { (states.last ?? base).core?.v }
    public var accelBias: Vec3? { (states.last ?? base).core?.b }

    /// The rotation the filter predicts at `t` (cutter → camera, real frame), or nil.
    public func predictedRotation(at t: Double) -> Mat3? { estimate(at: t)?.rotation }

    private func output(_ core: Core, imu: IMUSample, at t: Double) -> FusedPose {
        let r = bodyRotation(core.a, imu, at: t)
        let origin = core.p - r * config.imuInBody
        let toGuard = r * (config.guardInBody - config.imuInBody)
        // guard position = p + R·d: d(guard) = δp − skew(R·d)·δθ
        let pp = core.cov.block(0, 0), pt = core.cov.block(0, 6), tt = core.cov.block(6, 6)
        let j = -1 * skew(toGuard)
        let g = pp + j * tt * j.transpose + pt * j.transpose + j * pt.transpose
        let sigmaPos = sqrt(max(0, g[0][0] + g[1][1] + g[2][2]))
        let sigmaRot = sqrt(max(0, (tt[0][0] + tt[1][1] + tt[2][2]) / 3)) * 180 / .pi
        return FusedPose(rotation: r, origin: origin, sigmaPosition: sigmaPos, sigmaRotationDeg: sigmaRot,
                         sinceTag: t - core.lastTagTime)
    }

    // MARK: Model

    /// The IMU's axes in C: A · Q (Q in the convention MountCalibration found).
    private func imuRotation(_ a: Mat3, _ imu: IMUSample) -> Mat3 { a * mount.chipRotation(imu.q) }

    /// The IMU's axes in C at time t, turned on from the sample by its gyro (t within ±50 ms of it).
    private func imuRotation(_ a: Mat3, _ imu: IMUSample, at t: Double) -> Mat3 {
        let dt = max(-0.05, min(0.05, t - imu.time))
        return imuRotation(a, imu) * expSO3(imu.gyro * dt)
    }

    /// Cutter body → C: A · Q · Bm.
    private func bodyRotation(_ a: Mat3, _ imu: IMUSample, at t: Double) -> Mat3 {
        imuRotation(a, imu, at: t) * mount.bodyToIMU
    }

    private func process(_ event: Event, _ state: inout State) {
        switch event {
        case .imu(let s):
            if var core = state.core {
                predict(&core, sample: s, previous: state.lastIMU)
                state.core = core
            }
            state.lastIMU = s
            zeroVelocity(&state, sample: s)
        case .tag(let tag):
            guard let imu = state.lastIMU, tag.time - imu.time < config.imuTimeout else { return }
            if var core = state.core {
                coast(&core, to: tag.time, imu: imu)
                update(&core, tag: tag, imu: imu)
                state.core = core
            } else {
                state.core = start(tag: tag, imu: imu)
            }
        case .contact(let contact):
            guard let imu = state.lastIMU, contact.time - imu.time < config.imuTimeout,
                  var core = state.core else { return }
            coast(&core, to: contact.time, imu: imu)
            update(&core, contact: contact, imu: imu)
            state.core = core
        }
    }

    private func start(tag: TagMeasurement, imu: IMUSample) -> Core {
        // A = R_CB · Bmᵀ · Qᵀ  (Q turned on to the tag's time by the gyro)
        let chip = imuRotation(.identity, imu, at: tag.time)
        let a = orthonormalized(tag.rotation * mount.bodyToIMU.transpose * chip.transpose)
        let p = tag.origin + tag.rotation * config.imuInBody
        var cov = Mat(12, 12)
        let (lat, depth, rot) = tagSigmas(tag)
        cov.setBlock(0, 0, Mat3(diagonal: Vec3(lat * lat, lat * lat, depth * depth)))
        cov.setBlock(3, 3, Mat3(diagonal: Vec3(repeating: 0.2 * 0.2)))
        cov.setBlock(6, 6, Mat3(diagonal: Vec3(repeating: rot * rot)))
        cov.setBlock(9, 9, Mat3(diagonal: Vec3(repeating: config.biasInitial * config.biasInitial)))
        return Core(p: p, v: .zero, a: a, b: .zero, cov: cov, time: tag.time, lastTagTime: tag.time)
    }

    private func predict(_ core: inout Core, sample: IMUSample, previous: IMUSample?) {
        let dt = sample.time - core.time
        guard dt > 0 else { return }
        if dt > config.maxIntegrateGap || previous.map({ sample.time - $0.time > config.maxIntegrateGap }) == true {
            propagate(&core, dt: dt, acceleration: nil)   // a hole in the IMU data
        } else {
            // trapezoid: the average of this sample's and the previous one's acceleration
            let rci = imuRotation(core.a, sample)
            var acc = rci * (sample.linearAcceleration - core.b)
            if let previous { acc = 0.5 * (acc + imuRotation(core.a, previous) * (previous.linearAcceleration - core.b)) }
            propagate(&core, dt: dt, acceleration: (acc, rci))
        }
    }

    /// Moves the state to a tag's time `t`, between IMU samples, with the latest sample's acceleration.
    private func coast(_ core: inout Core, to t: Double, imu: IMUSample) {
        let dt = t - core.time
        guard dt > 0 else { return }
        let rci = imuRotation(core.a, imu)
        propagate(&core, dt: dt, acceleration: (rci * (imu.linearAcceleration - core.b), rci))
    }

    /// One prediction step. `acceleration` = (acceleration in C, IMU axes → C), or nil for a gap in
    /// the IMU data: then it moves on at constant velocity and the uncertainty grows faster.
    private func propagate(_ core: inout Core, dt: Double, acceleration: (acc: Vec3, rci: Mat3)?) {
        var phi = Mat.identity(12)
        var q = Mat(12, 12)
        phi.setBlock(0, 3, Mat3.identity * dt)
        let qa: Double
        if let (acc, rci) = acceleration {
            let decay = exp(-dt / config.velocityTau)
            core.p += core.v * dt + 0.5 * acc * dt * dt
            core.v = (core.v + acc * dt) * decay
            phi.setBlock(3, 3, Mat3.identity * decay)
            phi.setBlock(3, 6, -1 * skew(acc) * dt)
            phi.setBlock(3, 9, -1 * rci * dt)
            qa = config.accelNoise * config.accelNoise
        } else {
            core.p += core.v * dt
            qa = 1.0   // (1 m/s²)² /Hz of unknown acceleration
        }
        q.setBlock(0, 0, Mat3.identity * (qa * dt * dt * dt / 3))
        q.setBlock(0, 3, Mat3.identity * (qa * dt * dt / 2))
        q.setBlock(3, 0, Mat3.identity * (qa * dt * dt / 2))
        q.setBlock(3, 3, Mat3.identity * (qa * dt))
        q.setBlock(6, 6, Mat3.identity * (config.alignWalk * config.alignWalk * dt))
        q.setBlock(9, 9, Mat3.identity * (config.biasWalk * config.biasWalk * dt))
        core.cov = phi * core.cov * phi.transposed + q
        core.cov.symmetrize()
        core.time += dt
    }

    private func zeroVelocity(_ state: inout State, sample: IMUSample) {
        let bias = state.core?.b ?? .zero
        let still = simd_length(sample.gyro) < config.stillGyro
            && simd_length(sample.linearAcceleration - bias) < config.stillAccel
        if !still { state.stillSince = nil; return }
        let since = state.stillSince ?? sample.time
        state.stillSince = since
        guard sample.time - since >= config.stillTime, var core = state.core else { return }
        var h = Mat(3, 12)
        h.setBlock(0, 3, Mat3.identity)
        let r = Mat3.identity * (config.zuptSigma * config.zuptSigma)
        _ = kalmanUpdate(&core, h: h, residual: [-core.v.x, -core.v.y, -core.v.z], noise: r3(r), gate: nil)
        state.core = core
    }

    private func tagSigmas(_ tag: TagMeasurement) -> (lateral: Double, depth: Double, rotation: Double) {
        let two = tag.tagsUsed >= 2
        let distance = max(0.15, tag.origin.z) / 0.4
        let quality = max(1, tag.rmsPx)
        var lateral = (two ? config.tagLateral2 : config.tagLateral1) * distance * quality
        var depth = (two ? config.tagDepth2 : config.tagDepth1) * distance * distance * quality
        var rotation = (two ? config.tagRot2 : config.tagRot1) * quality
        if tag.ambiguous { depth *= 2; rotation *= 4; lateral *= 1.5 }
        return (lateral, depth, rotation)
    }

    private func update(_ core: inout Core, tag: TagMeasurement, imu: IMUSample) {
        let rPred = bodyRotation(core.a, imu, at: tag.time)
        let lever = rPred * config.imuInBody
        let predictedOrigin = core.p - lever
        let rp = tag.origin - predictedOrigin
        let rr = logSO3(tag.rotation * rPred.transpose)
        var h = Mat(6, 12)
        h.setBlock(0, 0, Mat3.identity)
        h.setBlock(0, 6, skew(lever))
        h.setBlock(3, 6, Mat3.identity)
        let (lat, depth, rot) = tagSigmas(tag)
        var noise = Mat(6, 6)
        noise.setBlock(0, 0, Mat3(diagonal: Vec3(lat * lat, lat * lat, depth * depth)))
        noise.setBlock(3, 3, Mat3(diagonal: Vec3(repeating: rot * rot)))
        let gap = tag.time - core.lastTagTime
        let accepted = kalmanUpdate(&core, h: h, residual: [rp.x, rp.y, rp.z, rr.x, rr.y, rr.z], noise: noise,
                                    gate: config.gate)
        let innovation = TagInnovation(time: tag.time, positionMm: simd_length(rp) * 1000,
                                       rotationDeg: simd_length(rr) * 180 / .pi, gap: gap, accepted: accepted)
        lastInnovation = innovation
        if gap >= 0.25 { lastReacquire = innovation }
        if accepted {
            core.rejects = 0
            core.lastTagTime = tag.time
        } else {
            core.rejects += 1
            rejectedTags += 1
            if core.rejects >= config.maxRejects {
                core = start(tag: tag, imu: imu)
                restarts += 1
            }
        }
    }

    /// Pressed pads lie on the head surface. Per pad: x = p + R·(pad − imuInBody) is the pad in C,
    /// its distance to the surface plane is nᵀ(x − q); measured value: `contactTarget`.
    /// With R_true = Exp(δθ)·R: δx = δp − skew(R·d)·δθ, so H = nᵀ·[I, 0, −skew(R·d), 0].
    private func update(_ core: inout Core, contact: ContactMeasurement, imu: IMUSample) {
        let r = bodyRotation(core.a, imu, at: contact.time)
        var rows: [(h: [Double], residual: Double)] = []
        var distances: [(id: Int, mm: Double)] = []
        for pad in contact.pads {
            let d = r * (pad.padInBody - config.imuInBody)
            let x = core.p + d
            let n = pad.normal
            let distance = simd_dot(n, x - pad.surfacePoint)
            distances.append((pad.id, distance * 1000))
            guard abs(distance - config.contactTarget) <= config.contactMaxDistance else { continue }
            let rot = -1 * (skew(d).transpose * n)          // (−nᵀ·skew(d))ᵀ
            rows.append(([n.x, n.y, n.z, 0, 0, 0, rot.x, rot.y, rot.z, 0, 0, 0], config.contactTarget - distance))
        }
        var accepted = false
        if config.useContact, !rows.isEmpty {
            var h = Mat(rows.count, 12)
            var noise = Mat(rows.count, rows.count)
            for (i, row) in rows.enumerated() {
                for j in 0..<12 { h[i, j] = row.h[j] }
                noise[i, i] = config.contactSigma * config.contactSigma
            }
            accepted = kalmanUpdate(&core, h: h, residual: rows.map(\.residual), noise: noise,
                                    gate: config.contactGate)
        }
        lastContactInnovation = ContactInnovation(time: contact.time, distancesMm: distances, accepted: accepted)
    }

    private func r3(_ m: Mat3) -> Mat {
        var out = Mat(3, 3)
        out.setBlock(0, 0, m)
        return out
    }

    /// Standard error-state update (Joseph form), then injects the correction. False if gated out.
    private func kalmanUpdate(_ core: inout Core, h: Mat, residual: [Double], noise: Mat, gate: Double?) -> Bool {
        let ht = h.transposed
        let s = h * core.cov * ht + noise
        guard let sInv = s.inverse() else { return false }
        if let gate {
            let d2 = zip(residual, sInv.times(residual)).reduce(0) { $0 + $1.0 * $1.1 }
            if d2 > gate { return false }
        }
        let k = core.cov * ht * sInv
        let dx = k.times(residual)
        let ikh = Mat.identity(12) - k * h
        core.cov = ikh * core.cov * ikh.transposed + k * noise * k.transposed
        core.cov.symmetrize()
        core.p += Vec3(dx[0], dx[1], dx[2])
        core.v += Vec3(dx[3], dx[4], dx[5])
        core.a = orthonormalized(expSO3(Vec3(dx[6], dx[7], dx[8])) * core.a)
        core.b += Vec3(dx[9], dx[10], dx[11])
        return true
    }
}
