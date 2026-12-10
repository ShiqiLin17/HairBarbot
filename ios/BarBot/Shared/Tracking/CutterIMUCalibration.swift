//
//  CutterIMUCalibration.swift
//  BarBot / HairBarbot (shared)
//
//  "Calibrate IMU" in the Cutter Track tab. Two steps, both with the tags in view:
//    1. Rest poses: hold the cutter still in 8 different orientations (≥ 30° apart, about more
//       than one axis). Each still moment with a good tag pose is one pose. This finds how the IMU
//       board sits in the cutter (MountCalibrator.solve).
//    2. Twist: turn the cutter back and forth quickly for 5 s. This measures how late the IMU
//       samples are (MountCalibrator.estimateLatency).
//  The math is in the CutterFusion package (tested there).
//

import CutterFusion
import Foundation
import simd

final class CutterIMUCalibration {
    enum Phase: Equatable {
        case restPoses
        case twist
        case finished(String)
        case failed(String)
    }

    static let posesWanted = 8
    static let maxPoses = 14
    static let minTurnDeg = 30.0
    static let stillGyro = 3.0 * .pi / 180     // rad/s
    static let stillTime = 0.4                 // s
    static let twistDuration = 5.0             // s

    private(set) var phase: Phase = .restPoses
    private(set) var poses: [MountCalibrator.RestPose] = []
    private(set) var result: MountCalibration?
    private(set) var hint: String?
    private(set) var still = false

    private let startLatency: Double
    private var recentGyro: [(time: Double, rate: Double)] = []
    private var latestChip: Quat?
    private var twistStart: Double?
    private var twistTags: [(time: Double, rotation: Mat3)] = []
    private var twistGyro: [(time: Double, rate: Vec3)] = []

    init(latency: Double) {
        startLatency = latency
    }

    var instruction: String {
        switch phase {
        case .restPoses:
            return "Step 1/2 · Hold the cutter still with a tag in view, then turn it to a new orientation "
                + "(≥ 30°: tilt, roll and turn) and hold again. Pose \(poses.count)/\(Self.posesWanted)"
                + (still ? " · holding…" : "")
        case .twist:
            let left = twistStart.map { t in max(0, Self.twistDuration - (twistGyro.last?.time ?? t) + t) }
            return "Step 2/2 · Twist the cutter back and forth quickly, tags in view"
                + (left.map { String(format: " · %.0f s", $0) } ?? "")
        case .finished(let text): return text
        case .failed(let text): return text
        }
    }

    /// Every IMU sample. `unshiftedTime` = its phone time before the latency is subtracted.
    func addIMU(_ s: IMUSample, unshiftedTime: Double) {
        latestChip = s.q
        recentGyro.append((s.time, simd_length(s.gyro)))
        recentGyro.removeAll { s.time - $0.time > Self.stillTime }
        if case .twist = phase, twistStart != nil {
            twistGyro.append((unshiftedTime, s.gyro))
        }
    }

    /// Every good tag pose (real camera frame). `clean` = low reprojection error and not ambiguous.
    func addTag(rotation: Mat3, time: Double, clean: Bool) {
        switch phase {
        case .restPoses:
            addRestPose(rotation: rotation, time: time, clean: clean)
        case .twist:
            if twistStart == nil { twistStart = time }
            twistTags.append((time, rotation))
            if time - (twistStart ?? time) >= Self.twistDuration { finishTwist() }
        default:
            break
        }
    }

    /// Skip the twist and keep the previous delay.
    func skipTwist() {
        guard case .twist = phase, var cal = result else { return }
        cal.latency = startLatency
        result = cal
        phase = .finished(summary(cal, latencyNote: "delay kept at"))
    }

    private func addRestPose(rotation: Mat3, time: Double, clean: Bool) {
        let window = recentGyro.filter { time - $0.time <= Self.stillTime }
        still = window.count >= 20 && window.allSatisfy { $0.rate < Self.stillGyro }
        guard still, clean, let chip = latestChip else { return }
        let far = poses.allSatisfy { rotationAngle($0.bodyToCamera, rotation) * 180 / .pi >= Self.minTurnDeg }
        guard far else {
            hint = "Turn it further (≥ 30° from every pose so far)."
            return
        }
        poses.append(MountCalibrator.RestPose(bodyToCamera: rotation, chip: chip))
        hint = nil
        guard poses.count >= Self.posesWanted else { return }
        switch MountCalibrator.solve(poses, latency: startLatency) {
        case .success(let cal):
            result = cal
            phase = .twist
        case .failure(let error):
            if case .poorFit = error {
                phase = .failed(error.description)
            } else if poses.count >= Self.maxPoses {
                phase = .failed(error.description)
            } else {
                hint = error.description + " Add another pose."
            }
        }
    }

    private func finishTwist() {
        guard var cal = result else { return }
        if let found = MountCalibrator.estimateLatency(tags: twistTags, gyro: twistGyro) {
            cal.latency = found.latency
            result = cal
            phase = .finished(summary(cal, latencyNote: "IMU delay"))
        } else {
            hint = "Not enough fast turning seen. Twist faster with the tags in view (or Skip)."
            twistStart = nil
            twistTags.removeAll()
            twistGyro.removeAll()
        }
    }

    private func summary(_ cal: MountCalibration, latencyNote: String) -> String {
        String(format: "Done · mount fit %.1f° rms from %d poses · %@ %.0f ms · chip quaternion %@",
               cal.residualDeg, cal.poses, latencyNote, cal.latency * 1000, cal.conjugate ? "N→I" : "I→N")
    }
}
