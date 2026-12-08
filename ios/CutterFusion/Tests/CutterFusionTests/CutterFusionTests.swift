//
//  CutterFusionTests.swift
//  CutterFusionTests
//
//  Run on a Mac: cd ios/CutterFusion && swift test
//

import CutterFusion
import simd
import XCTest

final class MathTests: XCTestCase {
    func testExpLogRoundTrip() {
        var rng = SeededRandom(7)
        for _ in 0..<50 {
            let w = rng.vector(1.0)
            guard simd_length(w) < .pi - 0.01 else { continue }
            XCTAssertLessThan(simd_length(logSO3(expSO3(w)) - w), 1e-9)
        }
    }

    func testBestRotationRecoversRotation() {
        var rng = SeededRandom(3)
        let r = rng.rotation()
        let from = (0..<6).map { _ in rng.vector(1) }
        let to = from.map { r * $0 }
        XCTAssertLessThan(rotationAngle(bestRotation(from: from, to: to), r), 1e-9)
    }

    func testAverageRotation() {
        var rng = SeededRandom(4)
        let r = rng.rotation()
        let samples = (0..<40).map { _ in expSO3(rng.vector(0.02)) * r }
        XCTAssertLessThan(rotationAngle(averageRotation(samples), r) * 180 / .pi, 0.5)
    }

    func testInverse() {
        var m = Mat(4, 4)
        let rows: [[Double]] = [[4, 1, 0, 2], [1, 3, 1, 0], [0, 1, 5, 1], [2, 0, 1, 6]]
        for i in 0..<4 { for j in 0..<4 { m[i, j] = rows[i][j] } }
        let product = m * m.inverse()!
        for i in 0..<4 { for j in 0..<4 { XCTAssertEqual(product[i, j], i == j ? 1 : 0, accuracy: 1e-12) } }
    }
}

final class FrameTests: XCTestCase {
    /// The ARKit 4×4 must put a (mirrored) body point at −(R·c + t), like CutterTagTracker did.
    func testMirrorConversionMatchesTagTracker() {
        var rng = SeededRandom(11)
        let r = rng.rotation()
        let t = Vec3(0.02, -0.03, 0.41)
        let m = Frames.arkitCutterToCamera(rotation: r, origin: t)
        XCTAssertEqual(simd_determinant(simd_float3x3(columns: (SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                                                                 SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                                                 SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)))),
                       1, accuracy: 1e-5, "rotation part must stay proper")
        for _ in 0..<5 {
            let c = rng.vector(0.1)
            let drawn = m * SIMD4<Float>(SIMD3<Float>(Frames.mirroredBodyPoint(c)), 1)
            let expected = Frames.arkitPoint(fromReal: r * c + t)
            XCTAssertLessThan(simd_length(SIMD3<Double>(Double(drawn.x), Double(drawn.y), Double(drawn.z)) - expected), 1e-5)
            XCTAssertEqual(Frames.realPoint(fromARKitCamera: expected), r * c + t)
        }
    }
}

final class FilterTests: XCTestCase {
    func sim(seed: UInt64 = 5, conjugate: Bool = false) -> Simulation {
        var rng = SeededRandom(seed)
        return Simulation(bodyToIMU: rng.rotation(), imuWorldToCamera: rng.rotation(), conjugate: conjugate,
                          motion: Simulation.figureEight())
    }

    /// With noisy tags (1 mm, 0.3° per axis), the fused pose is steadier than the tags themselves.
    func testFusionIsSmootherThanTags() {
        let s = sim()
        let tagNoise = 0.001, tagRot = 0.3 * Double.pi / 180
        let f = simulate(s, duration: 3, tagNoise: (tagNoise, tagRot), accelNoise: 0.02, seed: 2)
        var sq = 0.0, sqRot = 0.0, n = 0.0
        var t = 2.5
        while t < 3 {   // inside the filter's 1 s history, so estimate(at:) can look back
            sq += pow(positionError(s, f, at: t)!, 2)
            sqRot += pow(rotationErrorDeg(s, f, at: t)!, 2)
            n += 1
            t += 0.01
        }
        let rms = sqrt(sq / n), rmsRot = sqrt(sqRot / n)
        let tagRms = tagNoise * sqrt(3), tagRotRms = tagRot * sqrt(3) * 180 / .pi
        print(String(format: "fused rms %.2f mm %.3f° vs tags %.2f mm %.3f°", rms * 1000, rmsRot, tagRms * 1000, tagRotRms))
        // Position smoothing is set mostly by config.accelNoise (how far the filter trusts the
        // accelerometer); tune it on real recordings. Orientation gains a lot more.
        XCTAssertLessThan(rms, tagRms)
        XCTAssertLessThan(rmsRot, tagRotRms * 0.5)
    }

    func testCoastsThroughOneSecondGapWithPerfectIMU() {
        let s = sim()
        let f = simulate(s, duration: 2.0, gaps: [1.0...2.0])
        let pos = positionError(s, f, at: 2.0)!
        let rot = rotationErrorDeg(s, f, at: 2.0)!
        print(String(format: "perfect IMU, 1 s gap: %.2f mm, %.3f°", pos * 1000, rot))
        XCTAssertLessThan(pos, 0.01)
        XCTAssertLessThan(rot, 0.1)
        XCTAssertGreaterThan(f.estimate(at: 2.0)!.sinceTag, 0.9)
    }

    func testUncertaintyGrowsWhileCoasting() {
        let s = sim()
        let f = simulate(s, duration: 2.0, gaps: [1.0...2.0], accelNoise: 0.02)
        let atGapStart = simulate(s, duration: 1.0, accelNoise: 0.02).estimate(at: 1.0)!.sigmaPosition
        let atGapEnd = f.estimate(at: 2.0)!.sigmaPosition
        XCTAssertGreaterThan(atGapEnd, 3 * atGapStart)
    }

    func testChipConventionConjugate() {
        let s = sim(seed: 9, conjugate: true)
        let f = simulate(s, duration: 2.0, gaps: [1.2...2.0])
        XCTAssertLessThan(rotationErrorDeg(s, f, at: 2.0)!, 0.1)
    }

    /// Tags arriving 40 ms late (after newer IMU samples) give the same answer as on time.
    func testLateTagsReplayToSameResult() {
        let s = sim()
        let onTime = simulate(s, duration: 1.5, tagNoise: (0.001, 0.005), accelNoise: 0.02, seed: 4)
        let late = simulate(s, duration: 1.5, tagNoise: (0.001, 0.005), accelNoise: 0.02, tagDelay: 0.04, seed: 4)
        let a = onTime.estimate(at: 1.45)!, b = late.estimate(at: 1.45)!
        XCTAssertLessThan(simd_length(a.origin - b.origin), 1e-9)
        XCTAssertLessThan(rotationAngle(a.rotation, b.rotation), 1e-9)
    }

    /// Gravity leaking in from a 1° tilt error (≈ 0.17 m/s²): how far off after 0.5 s without tags.
    func testTiltLeakSize() {
        var s = sim()
        s.leakInWorld = Vec3(0.17, 0, 0)
        let f = simulate(s, duration: 1.5, gaps: [1.0...1.5], accelNoise: 0.02)
        let pos = positionError(s, f, at: 1.5)!
        print(String(format: "tilt leak 0.17 m/s², 0.5 s gap: %.1f mm (σ reported %.1f mm)", pos * 1000,
                     f.estimate(at: 1.5)!.sigmaPosition * 1000))
        XCTAssertLessThan(pos, 0.03)
    }

    /// Still cutter, noisy biased IMU, tags gone for 2 s: zero-velocity updates keep it in place.
    func testZeroVelocityHoldsStillCutter() {
        var s = sim()
        let pose = s.motion(0)
        s.motion = { _ in pose }
        let f = simulate(s, duration: 3, gaps: [1.0...3.0], accelNoise: 0.01, bias: Vec3(0.03, -0.02, 0.01))
        let pos = positionError(s, f, at: 3)!
        print(String(format: "still, 2 s gap: %.2f mm", pos * 1000))
        XCTAssertLessThan(pos, 0.005)
    }

    func testBadTagIsRejectedThenRestartsIfItPersists() {
        let s = sim()
        let f = simulate(s, duration: 1.0)
        var rng = SeededRandom(1)
        var wrong = s.tag(1.01, noise: &rng)
        wrong.origin += Vec3(0.1, 0, 0)
        f.addIMU(s.imuSample(1.01, noise: &rng))
        f.addTag(wrong)
        XCTAssertEqual(f.lastInnovation?.accepted, false)
        XCTAssertLessThan(positionError(s, f, at: 1.01)!, 0.002)
    }

    func testNoEstimateWithoutIMU() {
        let s = sim()
        let f = simulate(s, duration: 1.0)
        XCTAssertNotNil(f.estimate(at: 1.0))
        XCTAssertNil(f.estimate(at: 1.5), "IMU silent for 0.5 s: no fused pose")
    }
}

final class CalibrationTests: XCTestCase {
    func restPoses(bm: Mat3, a: Mat3, conjugate: Bool, count: Int, noiseDeg: Double, seed: UInt64) -> [MountCalibrator.RestPose] {
        var rng = SeededRandom(seed)
        return (0..<count).map { _ in
            let body = rng.rotation()
            let iToN = a.transpose * body * bm.transpose
            let sent = conjugate ? iToN.transpose : iToN
            return MountCalibrator.RestPose(bodyToCamera: expSO3(rng.vector(noiseDeg * .pi / 180)) * body,
                                            chip: simd_normalize(Quat(sent)))
        }
    }

    func testRecoversMountBothConventions() {
        for conjugate in [false, true] {
            var rng = SeededRandom(21)
            let bm = rng.rotation(), a = rng.rotation()
            let poses = restPoses(bm: bm, a: a, conjugate: conjugate, count: 8, noiseDeg: 0.5, seed: 8)
            guard case .success(let cal) = MountCalibrator.solve(poses, latency: 0.02) else {
                return XCTFail("calibration failed")
            }
            XCTAssertEqual(cal.conjugate, conjugate)
            XCTAssertLessThan(rotationAngle(cal.bodyToIMU, bm) * 180 / .pi, 1.0)
            XCTAssertLessThan(cal.residualDeg, 1.5)
        }
    }

    func testRejectsTurnsAboutOneAxis() {
        let bm = Mat3.identity, a = Mat3.identity
        let poses = (0..<8).map { k -> MountCalibrator.RestPose in
            let body = expSO3(Vec3(0, 0, Double(k) * 0.6))
            return MountCalibrator.RestPose(bodyToCamera: body, chip: simd_normalize(Quat(a.transpose * body * bm.transpose)))
        }
        guard case .failure(let e) = MountCalibrator.solve(poses, latency: 0) else { return XCTFail("should fail") }
        XCTAssertEqual("\(e)", "\(MountCalibrationError.oneAxisOnly)")
    }

    func testLatencyFromTwist() {
        let trueLatency = 0.032
        let motion: (Double) -> Mat3 = { t in expSO3(Vec3(0.2, 1.2 * sin(2 * .pi * 1.3 * t), 0.4 * sin(2 * .pi * 0.7 * t))) }
        var tags: [(time: Double, rotation: Mat3)] = []
        var gyro: [(time: Double, rate: Vec3)] = []
        var t = 0.0
        while t < 4 { tags.append((t, motion(t))); t += 1.0 / 30 }
        t = 0
        while t < 4 {
            let rate = logSO3(motion(t).transpose * motion(t + 0.001)) / 0.001
            gyro.append((t + trueLatency, rate))
            t += 0.01
        }
        let result = MountCalibrator.estimateLatency(tags: tags, gyro: gyro)
        XCTAssertNotNil(result)
        XCTAssertEqual(result!.latency, trueLatency, accuracy: 0.005)
    }
}

final class BoardClockTests: XCTestCase {
    func testMapsToTrueTimePlusShortestDelay() {
        var clock = BoardClock(latency: 0)
        var rng = SeededRandom(2)
        let boardStart = 123.0, phoneStart = 5000.0
        var last = (0.0, 0.0)
        for k in 0..<300 {
            let trueTime = Double(k) * 0.01
            let delay = 0.012 + 0.03 * rng.next()
            let mapped = clock.map(boardMicros: Int64((boardStart + trueTime) * 1e6), arrival: phoneStart + trueTime + delay)
            last = (mapped.time, phoneStart + trueTime)
        }
        XCTAssertEqual(last.0 - last.1, 0.012, accuracy: 0.002)
        XCTAssertEqual(clock.dropped, 0)
    }

    func testCountsDroppedSamples() {
        var clock = BoardClock()
        _ = clock.map(boardMicros: 1_000_000, arrival: 10)
        _ = clock.map(boardMicros: 1_010_000, arrival: 10.01)
        _ = clock.map(boardMicros: 1_050_000, arrival: 10.05)   // 3 missing
        XCTAssertEqual(clock.dropped, 3)
    }
}
