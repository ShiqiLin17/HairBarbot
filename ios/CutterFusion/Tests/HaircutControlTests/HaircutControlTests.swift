//
//  HaircutControlTests.swift
//  HaircutControlTests
//
//  The haircut loop's logic, without a phone or a cutter.
//

import Foundation
import simd
import XCTest
@testable import HaircutControl

// MARK: - The Swift styles match Shiqi's pc/styles.py

final class StyleParityTests: XCTestCase {
    struct Golden: Decodable {
        struct Plan: Decodable {
            var lengths: [String: Double]
            var fade_to: Double?
            var rows: [[Double]]
        }
        var yaws: [Double]
        var pitches: [Double]
        var plans: [String: Plan]
        var max_pitch: [Double]
        var regions: [[String]]
    }

    func loadGolden() throws -> Golden {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "style_golden", withExtension: "json"),
                                "run python3 tools/style_golden.py")
        return try JSONDecoder().decode(Golden.self, from: Data(contentsOf: url))
    }

    func testGuardLengthMatchesPython() throws {
        let g = try loadGolden()
        XCTAssertEqual(Set(g.plans.keys).subtracting(["custom_mixed"]), Set(HaircutStyles.all.map(\.key)),
                       "the Swift and Python style lists differ")
        var checked = 0
        for (key, gp) in g.plans {
            var lengths = [HeadRegion: Double]()
            for (k, v) in gp.lengths { lengths[try XCTUnwrap(HeadRegion(rawValue: k))] = v }
            let plan = HaircutPlan(key: key, name: key, detail: "", lengths: lengths, fadeTo: gp.fade_to)
            if let builtIn = HaircutStyles.all.first(where: { $0.key == key }) {
                XCTAssertEqual(builtIn.lengths, plan.lengths, "\(key): lengths differ from pc/styles.py")
                XCTAssertEqual(builtIn.fadeTo, plan.fadeTo, "\(key): fade differs from pc/styles.py")
            }
            for (pi, pitch) in g.pitches.enumerated() {
                for (yi, yaw) in g.yaws.enumerated() {
                    let swift = GuardMap.length(yaw: yaw, pitch: pitch, plan: plan)
                    XCTAssertEqual(swift, gp.rows[pi][yi], accuracy: 0.01, "\(key) at yaw \(yaw), pitch \(pitch)")
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }

    func testCutZoneAndRegionsMatchPython() throws {
        let g = try loadGolden()
        for (yi, yaw) in g.yaws.enumerated() {
            XCTAssertEqual(GuardMap.maxPitch(yaw: yaw), g.max_pitch[yi], accuracy: 1e-9, "max pitch at \(yaw)")
        }
        for (pi, pitch) in g.pitches.enumerated() {
            for (yi, yaw) in g.yaws.enumerated() {
                let py = g.regions[pi][yi] == "nape" ? "neck" : g.regions[pi][yi]
                XCTAssertEqual(GuardMap.regionName(yaw: yaw, pitch: pitch), py, "region at \(yaw), \(pitch)")
            }
        }
    }

    func testRaisedPlanRespectsCutterMinimum() {
        let fade = HaircutStyles.all.first { $0.key == "fade" }!
        let raised = fade.raised(toAtLeast: 15.6)
        XCTAssertEqual(raised.length(.nape), 15.6)
        XCTAssertEqual(raised.fadeTo, 15.6)
        XCTAssertEqual(raised.length(.top), 25)
        XCTAssertEqual(raised.shortest, 15.6, accuracy: 1e-9)
        XCTAssertEqual(fade.longest, 25)
    }
}

// MARK: - Spots and the head surface

final class HeadGeometryTests: XCTestCase {
    func testSpotRoundTrip() {
        for yaw in stride(from: -170.0, through: 180, by: 17) {
            for pitch in stride(from: 5.0, through: 120, by: 11) {
                let s = HeadSphere.spot(Spot(yaw: yaw, pitch: pitch).direction)
                XCTAssertEqual(s.yaw, yaw, accuracy: 1e-9)
                XCTAssertEqual(s.pitch, pitch, accuracy: 1e-9)
            }
        }
        // conventions: +x is the person's left, +z the face, +y up
        XCTAssertEqual(HeadSphere.spot(SIMD3(1, 0, 0)).yaw, 90, accuracy: 1e-9)
        XCTAssertEqual(HeadSphere.spot(SIMD3(0, 0, 1)).yaw, 0, accuracy: 1e-9)
        XCTAssertEqual(HeadSphere.spot(SIMD3(0, 1, 0)).pitch, 0, accuracy: 1e-9)
    }

    func testDiscStaysWithinRadius() {
        let c = Spot(yaw: 40, pitch: 60).direction
        let disc = HeadSphere.disc(around: c, radius: 15)
        XCTAssertGreaterThan(disc.count, 40)
        for d in disc { XCTAssertLessThanOrEqual(HeadSphere.angle(c, d), 15 + 1e-6) }
        XCTAssertGreaterThan(disc.map { HeadSphere.angle(c, $0) }.max()!, 14.9)
    }

    func testCenterRuleMatchesPreview() {
        // a box of points: crown at y = 0.2, face at z = 0.1, back at z = -0.1
        let v: [Float] = [0, 0.2, 0, 0, 0.1, 0.1, 0, 0.1, -0.1, 0, -0.1, 0.12]
        let c = HeadSurface.center(vertices: v)
        XCTAssertEqual(c.y, 0.085, accuracy: 1e-6)
        XCTAssertEqual(c.z, 0, accuracy: 1e-6)   // the low point at z = 0.12 is below ear level
    }

    /// A round mesh (UV sphere), as triangles, like a fitted FLAME head.
    static func sphereMesh(center: SIMD3<Float>, radius: Float, rings: Int = 40, segments: Int = 72)
        -> (vertices: [Float], triangles: [UInt32]) {
        var v = [Float](), t = [UInt32]()
        for r in 0...rings {
            let theta = Float(r) / Float(rings) * .pi
            for s in 0..<segments {
                let phi = Float(s) / Float(segments) * 2 * .pi
                let p = center + radius * SIMD3(sin(theta) * sin(phi), cos(theta), sin(theta) * cos(phi))
                v += [p.x, p.y, p.z]
            }
        }
        for r in 0..<rings {
            for s in 0..<segments {
                let a = UInt32(r * segments + s), b = UInt32(r * segments + (s + 1) % segments)
                let c = a + UInt32(segments), d = b + UInt32(segments)
                t += [a, c, b, b, c, d]
            }
        }
        return (v, t)
    }

    func testSurfaceFromMeshFindsTheSpotAnAxisFaces() {
        // crown at y = 0.215 → centre at y = 0.1 (11.5 cm below), which is this sphere's centre
        let m = Self.sphereMesh(center: SIMD3(0, 0.1, 0), radius: 0.115)
        let surface = HeadSurface(vertices: m.vertices, triangles: m.triangles)
        XCTAssertEqual(surface.center.y, 0.1, accuracy: 0.002)
        XCTAssertEqual(surface.meanRadius, 0.115, accuracy: 0.002)
        for s in [Spot(yaw: 0, pitch: 20), Spot(yaw: 90, pitch: 60), Spot(yaw: -150, pitch: 85), Spot(yaw: 179, pitch: 40)] {
            let hit = try! XCTUnwrap(surface.spotFacing(s.direction))
            XCTAssertLessThan(HeadSphere.angle(hit.spot.direction, s.direction), 4, "\(s) → \(hit.spot)")
        }
    }
}

// MARK: - Locator

final class LocatorTests: XCTestCase {
    let surface = HeadSurface(sphereCenter: SIMD3(0, 0.1, 0), radius: 0.09)
    var locator: HeadSpotLocator { HeadSpotLocator(surface: surface) }

    func point(_ s: Spot, r: Double = 0.09) -> SIMD3<Double> { surface.center + s.direction * r }

    func testPositionOnly() throws {
        let s = Spot(yaw: 60, pitch: 50)
        let got = try XCTUnwrap(locator.locate(LocatorInput(guardPoint: point(s), positionSigma: 0.003)))
        XCTAssertEqual(got.source, .position)
        XCTAssertLessThan(HeadSphere.angle(got.spot.direction, s.direction), 0.1)
        XCTAssertEqual(got.sigmaDeg, atan2(0.003, 0.09) * 180 / .pi, accuracy: 0.01)
    }

    func testStalePositionIsIgnored() {
        let s = Spot(yaw: 60, pitch: 50)
        XCTAssertNil(locator.locate(LocatorInput(guardPoint: point(s), positionSigma: 0.02)))
    }

    func testOrientationNeedsTwoPads() throws {
        let s = Spot(yaw: 170, pitch: 70)   // back of the head: no tags
        let axis = -s.direction
        XCTAssertNil(locator.locate(LocatorInput(intoScalp: axis, padsPressed: 1)))
        let got = try XCTUnwrap(locator.locate(LocatorInput(intoScalp: axis, padsPressed: 2)))
        XCTAssertEqual(got.source, .orientation)
        XCTAssertLessThan(HeadSphere.angle(got.spot.direction, s.direction), 3)
        XCTAssertGreaterThanOrEqual(got.sigmaDeg, 6)
    }

    func testBothAgreeBlend() throws {
        let s = Spot(yaw: -80, pitch: 55)
        let tilted = Spot(yaw: -75, pitch: 55)
        let got = try XCTUnwrap(locator.locate(LocatorInput(guardPoint: point(s), positionSigma: 0.002,
                                                            intoScalp: -tilted.direction, padsPressed: 3)))
        XCTAssertEqual(got.source, .both)
        XCTAssertFalse(got.unsure)
        // the sure position answer dominates
        XCTAssertLessThan(HeadSphere.angle(got.spot.direction, s.direction), 1)
    }

    func testDisagreementIsUnsure() throws {
        let got = try XCTUnwrap(locator.locate(LocatorInput(guardPoint: point(Spot(yaw: 0, pitch: 40)), positionSigma: 0.002,
                                                            intoScalp: -Spot(yaw: 90, pitch: 40).direction, padsPressed: 3)))
        XCTAssertTrue(got.unsure)
        XCTAssertGreaterThan(got.disagreeDeg ?? 0, 15)
    }

    func testHoveringFarOffTheHeadIsNotASpot() {
        let s = Spot(yaw: 0, pitch: 30)
        XCTAssertNil(locator.locate(LocatorInput(guardPoint: point(s, r: 0.2), positionSigma: 0.002)))
    }
}

// MARK: - Planner and commands

final class PlannerTests: XCTestCase {
    let fade = HaircutStyles.all.first { $0.key == "fade" }!
    let planner = CutPlanner()

    func testFootprintMaxIsNeverShorterThanThePoint() {
        for plan in HaircutStyles.all {
            for yaw in stride(from: -180.0, through: 180, by: 20) {
                for pitch in stride(from: 0.0, through: 100, by: 10) {
                    let point = GuardMap.length(yaw: yaw, pitch: pitch, plan: plan)
                    let fp = planner.footprintMax(at: Spot(yaw: yaw, pitch: pitch), radiusDeg: 12, plan: plan)
                    XCTAssertGreaterThanOrEqual(fp, point - 1e-9, "\(plan.key) at \(yaw), \(pitch)")
                }
            }
        }
    }

    func testFootprintIsLongerOnAFadeAndEqualOnAnEvenCut() {
        let s = Spot(yaw: 90, pitch: 60)   // middle of the fade on the left side
        let point = GuardMap.length(yaw: s.yaw, pitch: s.pitch, plan: fade)
        let fp = planner.target(for: LocatedSpot(spot: s, sigmaDeg: 0, source: .position), plan: fade, limits: .styleRange)
        XCTAssertGreaterThan(fp, point + 0.5)
        XCTAssertLessThan(fp, point + 5)
        let even = HaircutStyles.all.first { $0.key == "even20" }!
        XCTAssertEqual(planner.target(for: LocatedSpot(spot: s, sigmaDeg: 5, source: .position), plan: even,
                                      limits: .styleRange), 20, accuracy: 1e-9)
    }

    func testUnsureOrUnknownGoesToTheLongest() {
        let s = Spot(yaw: 90, pitch: 70)
        XCTAssertEqual(planner.target(for: nil, plan: fade, limits: .styleRange), 25)
        XCTAssertEqual(planner.target(for: LocatedSpot(spot: s, sigmaDeg: 2, source: .both, unsure: true),
                                      plan: fade, limits: .styleRange), 25)
        XCTAssertEqual(planner.target(for: LocatedSpot(spot: s, sigmaDeg: 25, source: .orientation),
                                      plan: fade, limits: .styleRange), 25)
    }

    func testBoardLimits() {
        let l = GuardLimits.fromBoard(hallMode: true, trigLen: 15.1)
        XCTAssertEqual(l.min, 15.6, accuracy: 1e-9)
        XCTAssertEqual(l.max, 25)
        XCTAssertEqual(GuardLimits.fromBoard(hallMode: false, trigLen: 15.1).min, 13.2, accuracy: 1e-9)
        let buzz = HaircutStyles.all.first { $0.key == "buzz" }!
        XCTAssertEqual(planner.target(for: LocatedSpot(spot: Spot(yaw: 0, pitch: 20), sigmaDeg: 1, source: .position),
                                      plan: buzz, limits: l), 15.6, accuracy: 1e-9)
    }
}

final class CommanderTests: XCTestCase {
    let limits = GuardLimits(min: 15.6, max: 25)

    func testRoundsUpAndSendsOnce() {
        var c = GuardCommander()
        XCTAssertEqual(c.next(need: 17.2, boardTarget: nil, limits: limits, now: 0), 17.5)
        XCTAssertNil(c.next(need: 17.2, boardTarget: 17.5, limits: limits, now: 0.2))
        XCTAssertNil(c.next(need: 17.4, boardTarget: 17.5, limits: limits, now: 0.4))
    }

    func testRateLimit() {
        var c = GuardCommander()
        XCTAssertNotNil(c.next(need: 20, boardTarget: nil, limits: limits, now: 0))
        XCTAssertNil(c.next(need: 24, boardTarget: 20, limits: limits, now: 0.05))
        XCTAssertEqual(c.next(need: 24, boardTarget: 20, limits: limits, now: 0.11), 24)
    }

    /// The firmware ignores a G within 0.5 mm of its target, so "a little longer" must clear that.
    func testLongerClearsTheFirmwareDeadband() {
        var c = GuardCommander()
        let v = c.next(need: 15.8, boardTarget: 15.63, limits: limits, now: 0)!
        XCTAssertGreaterThanOrEqual(v, 15.8)
        XCTAssertGreaterThanOrEqual(v - 15.63, 0.5 - 1e-9)
    }

    func testShorterOnlyWhenClearlyNeededAndNeverBelowNeed() {
        var c = GuardCommander()
        // board at 18, need 17.6: harmlessly longer by 0.4 → nothing
        XCTAssertNil(c.next(need: 17.6, boardTarget: 18, limits: limits, now: 0))
        // need 17.1: 0.9 longer → shorten, but never below the need, and far enough for the firmware
        let v = c.next(need: 17.1, boardTarget: 18, limits: limits, now: 1)!
        XCTAssertGreaterThanOrEqual(v, 17.1)
        XCTAssertGreaterThanOrEqual(18 - v, 0.5 - 1e-9)
    }

    func testNoFlickerAtAStep() {
        var c = GuardCommander()
        var board = 18.0
        var sends = 0
        for k in 0..<200 {
            let need = 17.5 + (k.isMultiple(of: 2) ? 0.02 : -0.02)
            if let v = c.next(need: need, boardTarget: board, limits: limits, now: Double(k) * 0.02) {
                board = v
                sends += 1
            }
        }
        XCTAssertLessThanOrEqual(sends, 1)
    }

    func testResendsALostCommandButNotTooOften() {
        var c = GuardCommander()
        XCTAssertEqual(c.next(need: 20, boardTarget: 18, limits: limits, now: 0), 20)
        // the board never got it
        XCTAssertNil(c.next(need: 20, boardTarget: 18, limits: limits, now: 0.2))
        XCTAssertEqual(c.next(need: 20, boardTarget: 18, limits: limits, now: 0.6), 20)
    }
}

// MARK: - Gate

final class GateTests: XCTestCase {
    let gate = CutGate()
    let side = LocatedSpot(spot: Spot(yaw: 90, pitch: 60), sigmaDeg: 3, source: .position)

    func input(stop: String? = nil, paused: Bool = false, face: Bool = true, located: LocatedSpot?? = nil,
               seated: Bool = true, guardNow: Double? = 18, need: Double = 18) -> CutGateInput {
        CutGateInput(stopReason: stop, paused: paused, faceTracked: face, located: located ?? side,
                     seated: seated, guardNow: guardNow, need: need)
    }

    func testPriorityOrder() {
        XCTAssertEqual(gate.state(input(stop: "FAULT", paused: true, face: false)), .stopped("FAULT"))
        XCTAssertEqual(gate.state(input(paused: true, face: false)), .paused)
        XCTAssertEqual(gate.state(input(face: false)), .faceLost)
        XCTAssertEqual(gate.state(input(located: .some(nil))), .noSpot)
        var unsure = side; unsure.unsure = true
        XCTAssertEqual(gate.state(input(located: unsure, guardNow: 13)), .unsure)
        let ear = LocatedSpot(spot: Spot(yaw: 90, pitch: 95), sigmaDeg: 3, source: .position)
        XCTAssertEqual(gate.state(input(located: ear, guardNow: 13)), .outside)
        XCTAssertEqual(gate.state(input(guardNow: 16, need: 18)), .lift)
        XCTAssertEqual(gate.state(input(guardNow: 20, need: 18)), .wait)
        XCTAssertEqual(gate.state(input(seated: false)), .place)
        XCTAssertEqual(gate.state(input(guardNow: 18.8, need: 18)), .cut)
    }

    func testShortGuardInTheAirIsNotLift() {
        XCTAssertEqual(gate.state(input(seated: false, guardNow: 15, need: 20)), .place)
    }

    func testOnlyStoppedIsRed() {
        let all: [CutState] = [.stopped("x"), .paused, .faceLost, .unsure, .noSpot, .outside, .lift, .wait, .place, .cut]
        XCTAssertEqual(all.filter { $0.tone == .stop }, [.stopped("x")])
        XCTAssertEqual(all.filter(\.isCutting), [.cut])
    }
}

// MARK: - Coverage

final class CoverageTests: XCTestCase {
    func testCellsOnlyInTheCutArea() {
        let g = CoverageGrid()
        XCTAssertGreaterThan(g.cells.count, 300)
        for c in g.cells { XCTAssertTrue(GuardMap.inCutZone(yaw: c.spot.yaw, pitch: c.spot.pitch)) }
        XCTAssertEqual(g.fraction, 0)
    }

    func testDwellMakesCellsDone() {
        var g = CoverageGrid()
        let s = Spot(yaw: 90, pitch: 60)
        g.add(s, dt: 0.2)
        XCTAssertFalse(g.isDone(near: s))
        g.add(s, dt: 0.25)
        XCTAssertTrue(g.isDone(near: s))
        XCTAssertFalse(g.isDone(near: Spot(yaw: -90, pitch: 60)))
        XCTAssertGreaterThan(g.fraction, 0)
        XCTAssertLessThan(g.fraction, 0.1)
        XCTAssertEqual(g.cutTime, 0.45, accuracy: 1e-9)
    }

    func testSweepingEverythingFinishesAndReportsAreas() {
        var g = CoverageGrid()
        var finished = Set<CoverageArea>()
        for pitch in stride(from: 0.0, through: 110, by: 4) {
            for yaw in stride(from: -180.0, through: 180, by: 4) where GuardMap.inCutZone(yaw: yaw, pitch: pitch) {
                finished.formUnion(g.add(Spot(yaw: yaw, pitch: pitch), dt: 0.25))
            }
        }
        XCTAssertGreaterThan(g.fraction, 0.97)
        XCTAssertNil(g.next)
        XCTAssertEqual(finished, Set(CoverageArea.allCases))
    }

    func testNextIsTheLeastCovered() {
        var g = CoverageGrid()
        for yaw in stride(from: 50.0, through: 130, by: 3) {
            for pitch in stride(from: 40.0, through: 75, by: 3) { g.add(Spot(yaw: yaw, pitch: pitch), dt: 1) }
        }
        XCTAssertTrue(g.isDone(.leftSide))
        XCTAssertNotEqual(g.next, .leftSide)
        XCTAssertNotNil(g.next)
    }
}
