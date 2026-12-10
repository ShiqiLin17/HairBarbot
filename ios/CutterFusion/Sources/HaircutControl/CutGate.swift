//
//  CutGate.swift
//  HaircutControl
//
//  "Can I cut here right now?" One answer per frame, for the status banner, the sounds and the
//  coverage count. Port of the permit checks in pc/controller.py `_tick`, adapted to the Rev 3
//  board: there is no clipper relay, so this is advice to the user, not a switch. The clipper's
//  own switch is the real blade stop.
//
//  Order matters: the first state that applies wins.
//

import Foundation

public enum CutState: Hashable, Sendable {
    /// FAULT, STOP, the guard lost its zero (EVT REHOME), or the Bluetooth link went quiet.
    case stopped(String)
    /// The user paused the haircut.
    case paused
    /// The phone can't see the face, so it doesn't know where the head is.
    case faceLost
    /// The two location answers disagree: show the cutter to the camera.
    case unsure
    /// The cutter's spot isn't known (in the air, out of view).
    case noSpot
    /// On the face, the ears or the neck: don't cut here.
    case outside
    /// The guard is shorter than this spot needs, with the cutter on the head: lift it now.
    case lift
    /// The guard is still moving to this spot's length (it's longer: harmless, just wait).
    case wait
    /// Everything is fine, but the cutter isn't pressed on the head.
    case place
    /// Cut here.
    case cut

    /// Short words for the banner.
    public var title: String {
        switch self {
        case .stopped: "Stopped"
        case .paused: "Paused"
        case .faceLost: "Face the phone"
        case .unsure: "Show the cutter"
        case .noSpot: "Finding the cutter"
        case .outside: "Not here"
        case .lift: "Lift the cutter"
        case .wait: "Wait for the guard"
        case .place: "Place the cutter"
        case .cut: "Cut here"
        }
    }

    /// One line of explanation under the banner.
    public var detail: String {
        switch self {
        case .stopped(let why): why
        case .paused: "The guard is set to the style's longest length. Resume when you're ready."
        case .faceLost: "Keep your face toward the phone so it can follow your head."
        case .unsure: "Turn the cutter so the phone's camera can see its tags for a moment."
        case .noSpot: "Rest the cutter on your head where the camera can see it."
        case .outside: "This is the face, ear or neck area. Move up onto the hair."
        case .lift: "The guard is shorter than this spot needs. Lift off until it catches up."
        case .wait: "Hold still or move slowly while the guard adjusts."
        case .place: "Press the cutter flat on your head."
        case .cut: "Move slowly and keep the cutter pressed flat."
        }
    }

    public enum Tone: Sendable { case stop, warn, ok, neutral }

    /// Status color role (design/style-guide.md): red only for stopped.
    public var tone: Tone {
        switch self {
        case .stopped: .stop
        case .lift, .wait, .faceLost, .unsure, .outside: .warn
        case .cut: .ok
        case .paused, .noSpot, .place: .neutral
        }
    }

    /// The spot counts as cut only in this state.
    public var isCutting: Bool { self == .cut }
}

public struct CutGateInput: Sendable {
    public var stopReason: String?
    public var paused: Bool
    public var faceTracked: Bool
    public var located: LocatedSpot?
    public var seated: Bool
    /// The guard's length now (mm), from the board.
    public var guardNow: Double?
    /// The length the planner wants here (mm).
    public var need: Double

    public init(stopReason: String? = nil, paused: Bool = false, faceTracked: Bool, located: LocatedSpot?,
                seated: Bool, guardNow: Double?, need: Double) {
        self.stopReason = stopReason
        self.paused = paused
        self.faceTracked = faceTracked
        self.located = located
        self.seated = seated
        self.guardNow = guardNow
        self.need = need
    }
}

public struct CutGate: Sendable {
    /// The guard counts as at the right length within this (mm), like GUARD_TOL on the PC.
    public var tolerance = 1.0
    /// Above this location uncertainty the spot isn't trusted (degrees), like CutPlanner.
    public var maxSigmaDeg = 20.0

    public init() {}

    public func state(_ i: CutGateInput) -> CutState {
        if let why = i.stopReason { return .stopped(why) }
        if i.paused { return .paused }
        if !i.faceTracked { return .faceLost }
        guard let located = i.located else { return .noSpot }
        if located.unsure { return .unsure }
        if located.sigmaDeg > maxSigmaDeg { return .noSpot }
        let inZone = GuardMap.inCutZone(yaw: located.spot.yaw, pitch: located.spot.pitch)
        guard let guardNow = i.guardNow else { return .noSpot }
        if i.seated {
            if !inZone { return .outside }
            if guardNow < i.need - tolerance { return .lift }
        }
        if guardNow > i.need + tolerance { return .wait }
        return i.seated ? .cut : .place
    }
}
