//
//  SimulatedHaircutTests.swift
//  HaircutControlTests
//
//  A whole haircut, simulated: the cutter sweeps the head in bands (like the app's practice mode),
//  a guard acts like the firmware's (about 5 mm/s, ignores changes under 0.5 mm, clamped to the
//  cutter's range) and the user follows the coaching (holds still on Wait, lifts on Lift).
//  Checks the two things that matter: hair is never cut shorter than the style, and the whole
//  head gets covered.
//

import Foundation
import simd
import XCTest
@testable import HaircutControl

final class SimulatedHaircutTests: XCTestCase {
    struct Result {
        var coverage: Double
        var seconds: Double
        /// Worst amount the guard was SHORTER than the style needs anywhere under the cutter, while cutting (mm).
        var worstTooShort: Double
        var commands: Int
        var lifts: Int
    }

    func simulate(_ plan: HaircutPlan, limits: GuardLimits, speed: Double = 20, sigmaDeg: Double = 1,
                  guardSpeed: Double = 5) -> Result {
        let surface = HeadSurface(sphereCenter: .zero, radius: 0.09)
        let locator = HeadSpotLocator(surface: surface)
        let planner = CutPlanner()
        let gate = CutGate()
        var commander = GuardCommander()
        var coverage = CoverageGrid()
        let cutPlan = plan.raised(toAtLeast: limits.min)

        var guardMM = limits.max, boardTarget = limits.max
        var t = 0.0
        let dt = 1.0 / 30
        var worst = 0.0, commands = 0, lifts = 0
        var lastState = CutState.noSpot

        for (n, pitch) in [12.0, 30, 45, 58, 70, 82, 94, 102].enumerated() {
            let forward = n.isMultiple(of: 2)
            var yaw = forward ? -175.0 : 175.0
            var steps = 0
            while (forward ? yaw <= 175 : yaw >= -175) && steps < 100_000 {
                steps += 1
                let inZone = GuardMap.inCutZone(yaw: yaw, pitch: pitch)
                // The user lifts on "Lift the cutter" until the guard has caught up.
                let seated = inZone && lastState != .lift
                let spot = Spot(yaw: yaw, pitch: pitch)
                let input = LocatorInput(guardPoint: spot.direction * 0.09, positionSigma: 0.09 * tan(sigmaDeg * .pi / 180),
                                         intoScalp: -spot.direction, rotationSigmaDeg: 1, padsPressed: seated ? 3 : 0)
                let located = locator.locate(input)
                let need = planner.target(for: located, plan: cutPlan, limits: limits)
                if let g = commander.next(need: need, boardTarget: boardTarget, limits: limits, now: t) {
                    commands += 1
                    let v = limits.clamp(g)
                    if abs(v - boardTarget) >= 0.5 { boardTarget = v }
                }
                guardMM += max(-guardSpeed * dt, min(guardSpeed * dt, boardTarget - guardMM))
                let state = gate.state(CutGateInput(faceTracked: true, located: located, seated: seated,
                                                    guardNow: guardMM, need: need))
                if state == .lift && lastState != .lift { lifts += 1 }
                if state.isCutting, let located {
                    coverage.add(located.spot, dt: dt)
                    // The truth: the longest style length anywhere under the real footprint.
                    let truth = planner.footprintMax(at: spot, radiusDeg: planner.footprintDeg, plan: cutPlan)
                    worst = max(worst, limits.clamp(truth) - guardMM)
                }
                lastState = state
                t += dt
                // The user holds still on Wait and Lift; moves faster over the face and ears.
                if state != .wait && state != .lift {
                    yaw += (forward ? 1 : -1) * (inZone ? speed : speed * 4) * dt
                }
            }
        }
        return Result(coverage: coverage.fraction, seconds: t, worstTooShort: worst, commands: commands, lifts: lifts)
    }

    let board = GuardLimits.fromBoard(hallMode: true, trigLen: 15.1)

    func testEveryStyleNeverCutsTooShortAndCoversTheHead() {
        for plan in HaircutStyles.all {
            let r = simulate(plan, limits: board)
            // The gate allows cutting within its 1 mm tolerance, never more.
            XCTAssertLessThanOrEqual(r.worstTooShort, CutGate().tolerance + 1e-6, "\(plan.key): cut too short")
            XCTAssertGreaterThan(r.coverage, 0.9, "\(plan.key): coverage \(r.coverage)")
            XCTAssertLessThan(r.seconds, 15 * 60, "\(plan.key): took \(r.seconds) s")
            // The firmware ignores tiny changes: we shouldn't be streaming hundreds of commands.
            XCTAssertLessThan(Double(r.commands) / r.seconds, 3, "\(plan.key): \(r.commands) commands in \(r.seconds) s")
        }
    }

    func testUncertainTrackingIsSlowerButStillSafe() {
        let fade = HaircutStyles.all.first { $0.key == "fade" }!
        let sure = simulate(fade, limits: board, sigmaDeg: 1)
        let unsure = simulate(fade, limits: board, sigmaDeg: 6)
        XCTAssertLessThanOrEqual(unsure.worstTooShort, CutGate().tolerance + 1e-6)
        XCTAssertGreaterThan(unsure.coverage, 0.9)
        print(String(format: "fade: sure %.0f s, %d lifts; unsure %.0f s, %d lifts",
                     sure.seconds, sure.lifts, unsure.seconds, unsure.lifts))
    }

    func testAFastHandIsCaughtByLift() {
        // Moving 3× faster than the guard can follow: the gate has to stop it cutting short.
        let classic = HaircutStyles.all.first { $0.key == "classic" }!
        let r = simulate(classic, limits: board, speed: 60)
        XCTAssertLessThanOrEqual(r.worstTooShort, CutGate().tolerance + 1e-6)
    }
}
