//
//  Simulation.swift
//  CutterFusionTests
//
//  A synthetic cutter moving in front of the camera, with what the IMU and the tags would report.
//

import CutterFusion
import Foundation
import simd

/// Deterministic random numbers (so test failures repeat).
struct SeededRandom {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }
    /// Normal(0, 1), Box-Muller.
    mutating func gaussian() -> Double {
        let u = max(next(), 1e-12), v = next()
        return sqrt(-2 * log(u)) * cos(2 * .pi * v)
    }
    mutating func vector(_ sigma: Double) -> Vec3 { Vec3(gaussian(), gaussian(), gaussian()) * sigma }
    mutating func rotation() -> Mat3 { expSO3(vector(1.5)) }
}

struct Simulation {
    var bodyToIMU: Mat3            // Bm
    var imuWorldToCamera: Mat3     // A
    var conjugate = false          // the chip sends N → I
    var config = FusionConfig()
    /// Cutter origin and body → camera rotation at time t.
    var motion: (Double) -> (origin: Vec3, rotation: Mat3)
    /// Extra acceleration error, constant in the IMU world N (models gravity leaking in from tilt error).
    var leakInWorld = Vec3.zero

    static func figureEight(amplitude: Double = 0.04, period: Double = 2) -> (Double) -> (origin: Vec3, rotation: Mat3) {
        let base = expSO3(Vec3(0.3, -2.0, 0.2))
        return { t in
            let w = 2 * Double.pi / period
            let origin = Vec3(amplitude * sin(w * t), amplitude * 0.5 * sin(2 * w * t), 0.4 + 0.01 * sin(w * t))
            let rotation = expSO3(Vec3(0.3 * sin(w * t), 0.4 * sin(0.7 * w * t), 0.2 * cos(w * t))) * base
            return (origin, rotation)
        }
    }

    func imuRotationInCamera(_ t: Double) -> Mat3 { motion(t).rotation * bodyToIMU.transpose }

    func imuPosition(_ t: Double) -> Vec3 {
        let m = motion(t)
        return m.origin + m.rotation * config.imuInBody
    }

    /// What the chip would send at time t.
    func imuSample(_ t: Double, noise: inout SeededRandom, accelNoise: Double = 0, bias: Vec3 = .zero) -> IMUSample {
        let h = 1e-3
        let rci = imuRotationInCamera(t)
        let accCamera = (imuPosition(t + h) - 2 * imuPosition(t) + imuPosition(t - h)) / (h * h)
        let linear = rci.transpose * (accCamera + imuWorldToCamera * leakInWorld) + bias + noise.vector(accelNoise)
        let gyro = logSO3(rci.transpose * imuRotationInCamera(t + h)) / h
        let iToN = imuWorldToCamera.transpose * rci
        let sent = conjugate ? iToN.transpose : iToN
        return IMUSample(time: t, q: simd_normalize(Quat(sent)), linearAcceleration: linear,
                         acceleration: linear, gyro: gyro, calibration: 0xFF)
    }

    func tag(_ t: Double, noise: inout SeededRandom, position: Double = 0, rotation: Double = 0,
             tagsUsed: Int = 2) -> TagMeasurement {
        let m = motion(t)
        return TagMeasurement(time: t, rotation: expSO3(noise.vector(rotation)) * m.rotation,
                              origin: m.origin + noise.vector(position), tagsUsed: tagsUsed, rmsPx: 0.5,
                              ambiguous: false)
    }

    var mount: MountCalibration {
        MountCalibration(bodyToIMU: bodyToIMU, conjugate: conjugate, latency: 0, residualDeg: 0, poses: 10)
    }
}

/// Feeds IMU at 100 Hz and tags at 30 Hz (except inside `gaps`) to a filter, in time order.
/// Returns the filter. `tagDelay` makes each tag arrive that much later (after newer IMU samples).
func simulate(_ sim: Simulation, duration: Double, gaps: [ClosedRange<Double>] = [], tagNoise: (Double, Double) = (0, 0),
         accelNoise: Double = 0, bias: Vec3 = .zero, tagDelay: Double = 0, seed: UInt64 = 1) -> CutterFusionFilter {
    let filter = CutterFusionFilter(config: sim.config, mount: sim.mount)
    var noise = SeededRandom(seed)
    var inputs: [(arrival: Double, add: (CutterFusionFilter) -> Void)] = []
    var t = 0.0
    while t <= duration + 1e-9 {
        let s = sim.imuSample(t, noise: &noise, accelNoise: accelNoise, bias: bias)
        inputs.append((t, { $0.addIMU(s) }))
        t += 0.01
    }
    t = 0.005
    while t <= duration {
        if !gaps.contains(where: { $0.contains(t) }) {
            let m = sim.tag(t, noise: &noise, position: tagNoise.0, rotation: tagNoise.1)
            inputs.append((t + tagDelay, { $0.addTag(m) }))
        }
        t += 1.0 / 30
    }
    for input in inputs.sorted(by: { $0.arrival < $1.arrival }) { input.add(filter) }
    return filter
}

func positionError(_ sim: Simulation, _ filter: CutterFusionFilter, at t: Double) -> Double? {
    guard let e = filter.estimate(at: t) else { return nil }
    return simd_length(e.origin - sim.motion(t).origin)
}

func rotationErrorDeg(_ sim: Simulation, _ filter: CutterFusionFilter, at t: Double) -> Double? {
    guard let e = filter.estimate(at: t) else { return nil }
    return rotationAngle(e.rotation, sim.motion(t).rotation) * 180 / .pi
}
