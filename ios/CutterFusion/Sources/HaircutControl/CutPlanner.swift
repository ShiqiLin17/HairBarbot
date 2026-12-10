//
//  CutPlanner.swift
//  HaircutControl
//
//  Which guard length to ask for, and when to send it.
//
//  Rule 1, never shorter than the style: the target is the LONGEST style length anywhere under the
//  cutter (a disc the size of the Flowbee's head, ~12°, grown by the location's uncertainty).
//  Too-long hair is fixed on the next pass; too-short hair can't be undone. It also gives the
//  guard a head start when the cutter moves from a short area toward a long one.
//
//  Rule 2, when unsure, go long: no spot, an unsure spot, or a very uncertain one → the style's
//  longest length.
//
//  Commands follow the firmware's `G <mm>` rules (hairbarbot_handheld.ino): clamped to the
//  cutter's real range, and ignored unless at least 0.5 mm from the board's current target. So
//  the commander works from the target the board reports, and rounds UP.
//

import Foundation

/// The lengths the cutter can actually reach today.
public struct GuardLimits: Hashable, Sendable {
    public var min: Double
    public var max: Double

    public init(min: Double, max: Double) {
        self.min = min
        self.max = max
    }

    /// The style range, before the cutter has reported its own.
    public static let styleRange = GuardLimits(min: GuardRange.min, max: GuardRange.max)

    /// From the firmware's settings (the GS status line): in Hall mode the shortest length is the
    /// measured zero + 0.5 mm, and never nearer the 12.7 mm hard stop than 13.2 mm.
    public static func fromBoard(hallMode: Bool, trigLen: Double) -> GuardLimits {
        let softMin = 12.7 + 0.5
        let lo = hallMode ? Swift.max(softMin, trigLen + 0.5) : softMin
        return GuardLimits(min: Swift.max(lo, GuardRange.min), max: GuardRange.max)
    }

    public func clamp(_ v: Double) -> Double { Swift.max(min, Swift.min(max, v)) }
}

public struct CutPlanner: Sendable {
    /// Half-width of the Flowbee's head on the scalp, degrees (the PC's COVER_RADIUS_DEG, ~40 mm wide).
    public var footprintDeg = 12.0
    /// Above this location uncertainty the spot isn't trusted at all (degrees).
    public var maxSigmaDeg = 20.0

    public init() {}

    /// The guard length to hold now (mm), within `limits`.
    public func target(for located: LocatedSpot?, plan: HaircutPlan, limits: GuardLimits) -> Double {
        guard let located, !located.unsure, located.sigmaDeg <= maxSigmaDeg else {
            return limits.clamp(plan.longest)
        }
        return limits.clamp(footprintMax(at: located.spot, radiusDeg: footprintDeg + located.sigmaDeg, plan: plan))
    }

    /// The longest style length inside a disc around `spot`.
    public func footprintMax(at spot: Spot, radiusDeg: Double, plan: HaircutPlan) -> Double {
        var best = -Double.infinity
        for d in HeadSphere.disc(around: spot.direction, radius: radiusDeg) {
            let s = HeadSphere.spot(d)
            best = Swift.max(best, GuardMap.length(yaw: s.yaw, pitch: s.pitch, plan: plan))
        }
        return best
    }
}

/// Turns the wanted length into `G <mm>` commands the firmware will act on.
public struct GuardCommander: Sendable {
    /// Lengths are sent on this grid, rounded up (mm).
    public var step = 0.5
    /// The firmware ignores a G closer than this to its current target (mm).
    public var firmwareDeadband = 0.5
    /// Shorten only when the board is this much longer than needed (mm): stops flicker at a step.
    public var shortenMargin = 0.75
    /// Never send more often than this (s).
    public var minInterval = 0.1
    /// Don't repeat the same value sooner than this (s): the board may be finishing a move.
    public var repeatInterval = 0.5

    public private(set) var lastSent: Double?
    private var lastTime = -Double.infinity

    public init() {}

    public mutating func reset() {
        lastSent = nil
        lastTime = -.infinity
    }

    /// - Parameters:
    ///   - need: the length wanted now (mm, already within the cutter's limits)
    ///   - boardTarget: the target the board reports (ST line), if known
    ///   - limits: the cutter's range
    ///   - now: seconds, any monotonic clock
    /// - Returns: the length to send as `G`, or nil to send nothing.
    public mutating func next(need: Double, boardTarget: Double?, limits: GuardLimits, now: Double) -> Double? {
        guard now - lastTime >= minInterval else { return nil }
        let up = limits.clamp((need / step - 1e-6).rounded(.up) * step)
        var send: Double?
        if let bt = boardTarget ?? lastSent {
            if bt < need - 0.05 {
                // The board is shorter than needed: go longer, far enough that the firmware acts.
                send = limits.clamp(Swift.max(up, bt + firmwareDeadband))
            } else if bt - need > shortenMargin {
                var v = up
                if bt - v < firmwareDeadband { v = bt - firmwareDeadband }
                if v >= need - 1e-9 { send = limits.clamp(v) }
            }
        } else {
            send = up
        }
        guard let value = send else { return nil }
        if let last = lastSent, abs(last - value) < 1e-6, now - lastTime < repeatInterval { return nil }
        lastSent = value
        lastTime = now
        return value
    }
}
