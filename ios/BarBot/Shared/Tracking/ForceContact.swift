//
//  ForceContact.swift
//  BarBot / HairBarbot (shared)
//
//  Turns the three raw force-pad readings into "pressed or not" per pad, for the contact update in
//  CutterFusion (each pressed pad = that point of the guard is on the scalp).
//
//  Per pad:
//    - baseline: what the pad reads unpressed, followed slowly while it's released (FSRs drift
//      and differ from pad to pad);
//    - on above baseline + threshold, off below baseline + 0.6 × threshold (hysteresis, so a press
//      near the threshold doesn't flicker);
//    - the change has to last 30 ms (one noisy reading doesn't count);
//    - nothing counts as pressed while the guard motor runs (the pads see motor shake, and the
//      firmware tells the user to lift the cutter anyway).
//
//  Binary on purpose: FSR readings are nonlinear and differ between pads, so force ratios would
//  need their own calibration to say anything about tilt. Three on/off pads already give it.
//

import Foundation

struct ForceContact {
    /// Raw counts above the baseline that mean "pressed" (the tab's Touching threshold).
    var threshold = 400
    /// Off below baseline + this fraction of the threshold.
    var releaseFraction = 0.6
    /// How long a change must last (s).
    var hold = 0.03
    /// Baseline follow rate while released (per sample; ~100 samples a second → about 1 s).
    var baselineRate = 0.01

    private(set) var pressed: [Bool] = [false, false, false]
    private(set) var baseline: [Double]?
    private var changeSince: [Double?] = [nil, nil, nil]

    var anyPressed: Bool { pressed.contains(true) }

    mutating func reset() {
        pressed = [false, false, false]
        baseline = nil
        changeSince = [nil, nil, nil]
    }

    /// One reading of the three pads at phone time `time`. `motorRunning`: the guard is moving.
    /// Returns the pressed state after it.
    @discardableResult
    mutating func update(force: [Int], time: Double, motorRunning: Bool) -> [Bool] {
        guard force.count == 3 else { return pressed }
        var base = baseline ?? force.map(Double.init)
        for i in 0..<3 {
            let value = Double(force[i])
            let above = value - base[i]
            let want: Bool
            if motorRunning {
                want = false
            } else if pressed[i] {
                want = above > Double(threshold) * releaseFraction
            } else {
                want = above > Double(threshold)
            }
            if want == pressed[i] {
                changeSince[i] = nil
            } else if motorRunning {
                pressed[i] = false      // drop at once: motor shake isn't contact
                changeSince[i] = nil
            } else if let since = changeSince[i] {
                if time - since >= hold {
                    pressed[i] = want
                    changeSince[i] = nil
                }
            } else {
                changeSince[i] = time
            }
            // Follow the baseline while released and not close to the threshold. Downward fast: a
            // first reading taken while pressed would otherwise hide that press for a long time.
            if value < base[i] {
                base[i] += 0.2 * (value - base[i])
            } else if !pressed[i], above < Double(threshold) * 0.5 {
                base[i] += baselineRate * (value - base[i])
            }
        }
        baseline = base
        return pressed
    }
}
