//
//  MountCalibration.swift
//  CutterFusion
//
//  How the IMU board sits in the cutter (Bm: body → IMU axes), which way round the chip's
//  quaternion is meant, and the IMU's time delay. Measured once with "Calibrate IMU":
//
//  1. Rest poses: hold the cutter still in ~8 different orientations with tags visible. For pose k,
//     the tags give R_k (body → camera) and the chip gives Q_k. With R_k = A · Q_k · Bm:
//         R_iᵀ R_j = Bmᵀ (Q_iᵀ Q_j) Bm
//     so each pair's relative turn has the same angle in both, and its axis in IMU axes maps to its
//     axis in body axes through Bmᵀ. Bm comes from fitting those axis pairs (Horn), A from averaging.
//     Both conventions for the chip's quaternion (I → N, or N → I) are tried; the lower residual wins.
//  2. Twist: turn the cutter back and forth quickly with tags visible. The delay that best lines up
//     the turn speed seen by the tags with the gyro's is the latency. Turn speed is the same in any
//     axes, so this doesn't need step 1.
//

import Foundation
import simd

public struct MountCalibration: Codable, Equatable, Sendable {
    /// Bm: cutter body axes → IMU axes, as a quaternion (x, y, z, w).
    public var bodyToIMUQuat: SIMD4<Double>
    /// True: the chip's quaternion is N → I, so it's transposed before use.
    public var conjugate: Bool
    /// Seconds the IMU samples are late after the board-clock mapping (BoardClock.latency).
    public var latency: Double
    /// Fit quality (rms degrees) and how many rest poses were used. 0 poses = not calibrated.
    public var residualDeg: Double
    public var poses: Int

    public init(bodyToIMU: Mat3, conjugate: Bool, latency: Double, residualDeg: Double, poses: Int) {
        bodyToIMUQuat = simd_normalize(Quat(bodyToIMU)).vector
        self.conjugate = conjugate
        self.latency = latency
        self.residualDeg = residualDeg
        self.poses = poses
    }

    /// Not calibrated yet: identity mount, 20 ms latency.
    public static let uncalibrated = MountCalibration(bodyToIMU: .identity, conjugate: false, latency: 0.02,
                                                      residualDeg: 0, poses: 0)

    public var isCalibrated: Bool { poses > 0 }

    public var bodyToIMU: Mat3 { Mat3(Quat(vector: bodyToIMUQuat)) }

    /// The chip's orientation as a rotation I → N.
    public func chipRotation(_ q: Quat) -> Mat3 {
        let r = Mat3(q)
        return conjugate ? r.transpose : r
    }
}

public enum MountCalibrationError: Error, CustomStringConvertible {
    case tooFewPoses(Int)
    case notEnoughTurn
    case oneAxisOnly
    case poorFit(Double)

    public var description: String {
        switch self {
        case .tooFewPoses(let n): "Only \(n) rest poses: need at least 5."
        case .notEnoughTurn: "The poses are too similar: turn the cutter at least 30° between poses."
        case .oneAxisOnly: "All turns were about one axis: also tilt the cutter forward/back and roll it."
        case .poorFit(let deg): String(format: "The fit is poor (%.1f° rms). Check the tag size and mounting, then retry.", deg)
        }
    }
}

public enum MountCalibrator {
    public struct RestPose: Sendable {
        public var bodyToCamera: Mat3   // from tags, real camera frame
        public var chip: Quat           // the chip's quaternion at the same moment
        public init(bodyToCamera: Mat3, chip: Quat) {
            self.bodyToCamera = bodyToCamera
            self.chip = chip
        }
    }

    public static let minPoses = 5
    public static let maxResidualDeg = 4.0

    /// Solves Bm and the chip convention from rest poses. Latency is left at `latency`.
    public static func solve(_ poses: [RestPose], latency: Double) -> Result<MountCalibration, MountCalibrationError> {
        guard poses.count >= minPoses else { return .failure(.tooFewPoses(poses.count)) }
        var best: (MountCalibration, Double)?
        var lastError: MountCalibrationError = .notEnoughTurn
        for conjugate in [false, true] {
            let chips = poses.map { p -> Mat3 in
                let r = Mat3(p.chip)
                return conjugate ? r.transpose : r
            }
            var imuAxes: [Vec3] = [], bodyAxes: [Vec3] = [], weights: [Double] = []
            for i in 0..<poses.count {
                for j in (i + 1)..<poses.count {
                    let x = logSO3(chips[i].transpose * chips[j])
                    let y = logSO3(poses[i].bodyToCamera.transpose * poses[j].bodyToCamera)
                    let angle = simd_length(y)
                    guard angle > 20 * .pi / 180, simd_length(x) > 1e-6 else { continue }
                    imuAxes.append(simd_normalize(x))
                    bodyAxes.append(simd_normalize(y))
                    weights.append(sin(min(angle, .pi / 2)))
                }
            }
            guard imuAxes.count >= 3 else { lastError = .notEnoughTurn; continue }
            // The turn axes must not all be parallel (second-largest spread clearly above zero)
            var spread = Mat(3, 3)
            for (k, a) in bodyAxes.enumerated() {
                for r in 0..<3 { for c in 0..<3 { spread[r, c] += weights[k] * a[r] * a[c] } }
            }
            let ev = symmetricEigen(spread).values
            guard ev[1] / max(ev[0], 1e-9) > 0.05 else { lastError = .oneAxisOnly; continue }

            // body axis = Bmᵀ · imu axis
            let bmT = bestRotation(from: imuAxes, to: bodyAxes, weights: weights)
            let bm = bmT.transpose
            let a = averageRotation(zip(poses, chips).map { p, q in p.bodyToCamera * bm.transpose * q.transpose })
            let residuals = zip(poses, chips).map { p, q in rotationAngle(p.bodyToCamera, a * q * bm) }
            let rms = sqrt(residuals.map { $0 * $0 }.reduce(0, +) / Double(residuals.count)) * 180 / .pi
            let cal = MountCalibration(bodyToIMU: bm, conjugate: conjugate, latency: latency, residualDeg: rms,
                                       poses: poses.count)
            if best == nil || rms < best!.1 { best = (cal, rms) }
        }
        guard let best else { return .failure(lastError) }
        if best.1 > maxResidualDeg { return .failure(.poorFit(best.1)) }
        return .success(best.0)
    }

    /// The delay (s) that best lines up the tags' turn speed with the gyro's. `tags` are (time,
    /// body → camera); `gyro` are (time without latency, rad/s). Returns nil without enough motion.
    public static func estimateLatency(tags: [(time: Double, rotation: Mat3)], gyro: [(time: Double, rate: Vec3)],
                                       range: ClosedRange<Double> = 0...0.15) -> (latency: Double, correlation: Double)? {
        // turn speed from consecutive tag poses, at the midpoint time
        var tagSpeed: [(Double, Double)] = []
        for k in 1..<max(tags.count, 1) {
            let dt = tags[k].time - tags[k - 1].time
            guard dt > 0.005, dt < 0.1 else { continue }
            let w = simd_length(logSO3(tags[k - 1].rotation.transpose * tags[k].rotation)) / dt
            tagSpeed.append(((tags[k].time + tags[k - 1].time) / 2, w))
        }
        let gyroSorted = gyro.sorted { $0.time < $1.time }
        guard tagSpeed.count >= 20, gyroSorted.count >= 50 else { return nil }
        let gyroSpeed = gyroSorted.map { ($0.time, simd_length($0.rate)) }
        guard (gyroSpeed.map(\.1).max() ?? 0) > 1.0 else { return nil }   // needs > ~60°/s turns

        func gyroAt(_ t: Double) -> Double? {
            var lo = 0, hi = gyroSpeed.count - 1
            guard t >= gyroSpeed[lo].0, t <= gyroSpeed[hi].0 else { return nil }
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if gyroSpeed[mid].0 <= t { lo = mid } else { hi = mid }
            }
            let (t0, v0) = gyroSpeed[lo], (t1, v1) = gyroSpeed[hi]
            if t1 - t0 > 0.05 { return nil }
            return t1 > t0 ? v0 + (v1 - v0) * (t - t0) / (t1 - t0) : v0
        }

        var best: (Double, Double)?
        var lag = range.lowerBound
        while lag <= range.upperBound {
            // a gyro reading for true time τ carries time τ + lag
            var xs: [Double] = [], ys: [Double] = []
            for (t, w) in tagSpeed {
                if let g = gyroAt(t + lag) { xs.append(w); ys.append(g) }
            }
            if xs.count >= 20 {
                let c = correlation(xs, ys)
                if best == nil || c > best!.1 { best = (lag, c) }
            }
            lag += 0.002
        }
        guard let best, best.1 > 0.5 else { return nil }
        return best
    }

    static func correlation(_ x: [Double], _ y: [Double]) -> Double {
        let n = Double(x.count)
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<x.count {
            sxy += (x[i] - mx) * (y[i] - my)
            sxx += (x[i] - mx) * (x[i] - mx)
            syy += (y[i] - my) * (y[i] - my)
        }
        return sxx > 0 && syy > 0 ? sxy / sqrt(sxx * syy) : 0
    }
}
