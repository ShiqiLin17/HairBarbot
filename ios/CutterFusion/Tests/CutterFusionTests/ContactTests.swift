//
//  ContactTests.swift
//  CutterFusionTests
//
//  Force-pad contact updates: a cutter held still against a sphere "head".
//

import CutterFusion
import Foundation
import simd
import XCTest

final class ContactTests: XCTestCase {
    /// The three pads (body frame, m): bottom left, bottom right, top (as in the session).
    static let pads = [Vec3(-0.012, -0.0831, -0.0172), Vec3(0.012, -0.0831, -0.0172), Vec3(0, -0.0831, 0.0156)]
    static let headRadius = 0.09

    /// A still cutter in front of the camera.
    func still(seed: UInt64 = 5) -> Simulation {
        var rng = SeededRandom(seed)
        let rotation = expSO3(Vec3(0.3, -2.0, 0.2))
        return Simulation(bodyToIMU: rng.rotation(), imuWorldToCamera: rng.rotation(),
                          motion: { _ in (Vec3(0.02, -0.01, 0.4), rotation) })
    }

    /// The head's center: in front of the guard face (body −Y), so the pads sit on its surface.
    func headCenter(_ sim: Simulation) -> Vec3 {
        let m = sim.motion(0)
        let face = m.origin + m.rotation * Vec3(0, -0.0831, 0)
        return face + m.rotation * Vec3(0, -1, 0) * Self.headRadius
    }

    /// The surface plane under each pad: through the true pad position, normal pointing out of the head.
    func contact(_ sim: Simulation, at t: Double, pads: [Int], surfaceShift: Vec3 = .zero) -> ContactMeasurement {
        let m = sim.motion(t)
        let c = headCenter(sim)
        return ContactMeasurement(time: t, pads: pads.map { i in
            let x = m.origin + m.rotation * Self.pads[i]
            return ContactPad(id: i, padInBody: Self.pads[i], surfacePoint: x + surfaceShift,
                              normal: simd_normalize(x - c))
        })
    }

    /// Feeds IMU at 100 Hz, one bad tag at the start, then contacts at 20 Hz (the session's rate) from
    /// `contactFrom`.
    func run(_ sim: Simulation, tag: TagMeasurement, duration: Double, pads: [Int], contactFrom: Double = 0.1,
             bias: Vec3 = .zero, config: FusionConfig? = nil, contactDelay: Double = 0,
             surfaceShift: Vec3 = .zero) -> CutterFusionFilter {
        var s = sim
        if let config { s.config = config }
        let filter = CutterFusionFilter(config: s.config, mount: s.mount)
        var noise = SeededRandom(1)
        var inputs: [(arrival: Double, add: (CutterFusionFilter) -> Void)] = []
        var t = 0.0, i = 0
        while t <= duration + 1e-9 {
            let sample = s.imuSample(t, noise: &noise, bias: bias)
            inputs.append((t, { $0.addIMU(sample) }))
            if !pads.isEmpty, t >= contactFrom, i % 5 == 0 {
                let c = contact(s, at: t + 0.002, pads: pads, surfaceShift: surfaceShift)
                inputs.append((t + 0.002 + contactDelay, { $0.addContact(c) }))
            }
            i += 1
            t = Double(i) * 0.01
        }
        inputs.append((tag.time, { $0.addTag(tag) }))
        for input in inputs.sorted(by: { $0.arrival < $1.arrival }) { input.add(filter) }
        return filter
    }

    /// A tag pose at 5 ms, off by `rotation` and `position`, trusted loosely (poor fit; ambiguous:
    /// orientation trusted even less).
    func badTag(_ sim: Simulation, rotation: Vec3 = .zero, position: Vec3 = .zero,
                ambiguous: Bool = true) -> TagMeasurement {
        let m = sim.motion(0.005)
        return TagMeasurement(time: 0.005, rotation: expSO3(rotation) * m.rotation, origin: m.origin + position,
                              tagsUsed: 2, rmsPx: 3, ambiguous: ambiguous)
    }

    /// Where the filter puts body point `p` at time t, minus where it really is (camera frame).
    func pointError(_ sim: Simulation, _ f: CutterFusionFilter, _ p: Vec3, at t: Double) -> Vec3 {
        let e = f.estimate(at: t)!, m = sim.motion(t)
        return (e.origin + e.rotation * p) - (m.origin + m.rotation * p)
    }

    /// Guard-face outward normal of the head at the pads (camera frame), from the true pose.
    func surfaceNormal(_ sim: Simulation) -> Vec3 { sim.motion(0).rotation * Vec3(0, 1, 0) }

    /// One pad pressed: fixes the distance to the head (along the normal), and leaves a sideways
    /// error alone (the pad could be anywhere on the surface).
    func testOnePadFixesDistanceOnly() {
        let s = still()
        let n = surfaceNormal(s)
        let sideways = simd_normalize(simd_cross(n, Vec3(0, 0, 1)))
        func errors(_ offset: Vec3, pads: [Int]) -> (along: Double, side: Double, filter: CutterFusionFilter) {
            let f = run(s, tag: badTag(s, position: offset, ambiguous: false), duration: 1.0, pads: pads)
            let e = pointError(s, f, Self.pads[0], at: 1.0)
            return (abs(simd_dot(e, n)), abs(simd_dot(e, sideways)), f)
        }
        let alongWithout = errors(0.006 * n, pads: []).along
        let alongWith = errors(0.006 * n, pads: [0])
        let sideWithout = errors(0.006 * sideways, pads: []).side
        let sideWith = errors(0.006 * sideways, pads: [0]).side
        print(String(format: "one pad: off along the normal %.2f → %.2f mm, off sideways %.2f → %.2f mm",
                     alongWithout * 1000, alongWith.along * 1000, sideWithout * 1000, sideWith * 1000))
        XCTAssertGreaterThan(alongWithout, 0.004)
        XCTAssertLessThan(alongWith.along, 0.0015)
        XCTAssertGreaterThan(sideWith, 0.75 * sideWithout)   // a little leaks through position-angle coupling
        XCTAssertEqual(alongWith.filter.lastContactInnovation?.distancesMm.count, 1)
        XCTAssertEqual(alongWith.filter.lastContactInnovation?.accepted, true)
    }

    /// Three pads pressed: also fixes the tilt against the head, but not the turn around the normal.
    func testThreePadsFixTiltNotSpin() {
        let s = still()
        let n = surfaceNormal(s)
        let tiltAxis = simd_normalize(simd_cross(n, Vec3(0, 0, 1)))
        let deg = Double.pi / 180
        let tag = badTag(s, rotation: 5 * deg * tiltAxis + 5 * deg * n)
        let f = run(s, tag: tag, duration: 2.0, pads: [0, 1, 2])
        let e = logSO3(f.estimate(at: 2.0)!.rotation * s.motion(2.0).rotation.transpose)
        let spin = abs(simd_dot(e, n)) / deg
        let tilt = simd_length(e - simd_dot(e, n) * n) / deg
        print(String(format: "three pads: tilt 5.0 → %.2f°, spin 5.0 → %.2f°", tilt, spin))
        // The pads are only about 3 cm apart and trusted to 4 mm each, so tilt comes in slowly:
        // contact mostly fixes the distance; tags stay the main source of orientation.
        XCTAssertLessThan(tilt, 4.0)
        XCTAssertGreaterThan(spin, 4.5)
    }

    /// A head surface 5 cm away from the cutter estimate is ignored (the head or cutter pose is wrong).
    func testFarContactIsIgnored() {
        let s = still()
        let tag = badTag(s)
        let n = surfaceNormal(s)
        let f = run(s, tag: tag, duration: 0.5, pads: [0, 1, 2], surfaceShift: 0.05 * n)
        let reference = run(s, tag: tag, duration: 0.5, pads: [])
        XCTAssertEqual(f.lastContactInnovation?.accepted, false)
        XCTAssertLessThan(simd_length(f.estimate(at: 0.5)!.origin - reference.estimate(at: 0.5)!.origin), 1e-9)
    }

    /// useContact off: contacts are logged but change nothing.
    func testContactOffChangesNothing() {
        let s = still()
        var config = FusionConfig()
        config.useContact = false
        let tag = badTag(s, position: Vec3(0.004, 0.003, -0.005))
        let f = run(s, tag: tag, duration: 0.5, pads: [0, 1, 2], config: config)
        let reference = run(s, tag: tag, duration: 0.5, pads: [], config: config)
        XCTAssertNotNil(f.lastContactInnovation)
        XCTAssertLessThan(simd_length(f.estimate(at: 0.5)!.origin - reference.estimate(at: 0.5)!.origin), 1e-9)
    }

    /// Contacts arriving 30 ms late (after newer IMU samples) give the same answer as on time.
    func testLateContactsReplayToSameResult() {
        let s = still()
        let tag = badTag(s, position: Vec3(0.004, 0.003, -0.005))
        let onTime = run(s, tag: tag, duration: 1.0, pads: [0, 2])
        let late = run(s, tag: tag, duration: 1.0, pads: [0, 2], contactDelay: 0.03)
        let a = onTime.estimate(at: 0.95)!, b = late.estimate(at: 0.95)!
        XCTAssertLessThan(simd_length(a.origin - b.origin), 1e-9)
        XCTAssertLessThan(rotationAngle(a.rotation, b.rotation), 1e-9)
    }

    /// Tags lost while the guard is on the head: contact keeps the distance to the head while the
    /// accelerometer bias would otherwise drift it away (zero-velocity updates off, as when moving).
    func testContactHoldsDistanceWhileCoasting() {
        let s = still()
        var config = FusionConfig()
        config.stillGyro = 0
        let tag = badTag(s, ambiguous: false)
        let n = surfaceNormal(s)
        let bias = Vec3(0.08, -0.06, 0.05)
        let with = run(s, tag: tag, duration: 1.5, pads: [0, 1, 2], bias: bias, config: config)
        let without = run(s, tag: tag, duration: 1.5, pads: [], bias: bias, config: config)
        func along(_ f: CutterFusionFilter) -> Double {
            abs(simd_dot(pointError(s, f, Self.pads[0], at: 1.5), n))
        }
        print(String(format: "coasting 1.5 s with bias: distance error %.2f mm without contact, %.2f mm with",
                     along(without) * 1000, along(with) * 1000))
        XCTAssertGreaterThan(along(without), 0.02)
        XCTAssertLessThan(along(with), 0.003)
    }
}
