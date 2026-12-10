//
//  HaircutSession.swift
//  HairBarbot
//
//  The haircut loop, on the phone. Every tracking frame:
//
//    tracking → where on the head (HeadSpotLocator)
//             → the length to hold there (CutPlanner: the longest style length under the cutter)
//             → "G <mm>" to the cutter when the board needs it (GuardCommander)
//             → can I cut here? (CutGate) → banner, sounds, voice
//             → coverage (CoverageGrid), only while the gate says "Cut here"
//
//  The logic is in the HaircutControl package (tested on a Mac). This file wires it to a
//  cutter source: the real one (ARKit + Bluetooth) or a practice one (a pretend cutter and
//  guard, so a style can be tried with no hardware, through the same code).
//
//  The Rev 3 board has no clipper relay: the gate coaches the user, it can't switch the blade.
//  What the phone does control is the guard: whenever it isn't sure, the guard goes long.
//

import Foundation
import HaircutControl
import Observation
import simd

/// Where the session's tracking and guard come from.
@MainActor
protocol CutterSource: AnyObject {
    /// Called every frame with the tracking and the board's state.
    var onTick: ((SourceTick) -> Void)? { get set }
    /// The lengths the guard can reach now.
    var limits: GuardLimits { get }
    func start()
    func stop()
    /// Asks for a guard length ("G").
    func setGuard(_ mm: Double)
    /// STOP: motor off now.
    func stopCutter()
    /// The session's current state, for a practice cutter that follows the coaching.
    func sessionState(_ state: CutState)
}

struct SourceTick {
    var sample: TrackSample
    /// The guard now and the board's target (mm), if known.
    var guardNow: Double?
    var boardTarget: Double?
    /// Set when the cutter can't be trusted to move the guard: link lost, fault, needs homing.
    var stopReason: String?
}

@MainActor
@Observable
final class HaircutSession {
    let plan: HaircutPlan
    let practice: Bool

    // MARK: What the screen shows (updated only when it changes)

    private(set) var state: CutState = .noSpot
    private(set) var spot: Spot?
    /// How unsure the spot is (degrees): the cutter ring grows with it.
    private(set) var sigmaDeg = 0.0
    private(set) var guardNow: Double?
    private(set) var need: Double
    private(set) var area: CoverageArea?
    private(set) var coverageFraction = 0.0
    private(set) var nextArea: CoverageArea?
    /// Goes up whenever more of the head is done (the head view redraws its hatch then).
    private(set) var coverageVersion = 0
    private(set) var paused = false
    private(set) var started = Date()
    private(set) var cutSeconds = 0.0
    /// Coverage is high enough to suggest finishing.
    private(set) var suggestFinish = false
    var voiceOn = true { didSet { sounds.isMuted = !voiceOn } }

    @ObservationIgnored private(set) var coverage = CoverageGrid()

    // MARK: Inside

    @ObservationIgnored private let source: CutterSource
    @ObservationIgnored private let locator: HeadSpotLocator
    @ObservationIgnored private let planner = CutPlanner()
    @ObservationIgnored private var commander = GuardCommander()
    @ObservationIgnored private let gate = CutGate()
    @ObservationIgnored private let sounds = ScanSounds()
    @ObservationIgnored private var lastTime: TimeInterval?
    @ObservationIgnored private var stopPressed = false
    @ObservationIgnored private var running = false
    // Spoken prompts: a state is announced once it has lasted a moment, and not again soon after.
    @ObservationIgnored private var candidate: (key: String, since: TimeInterval)?
    @ObservationIgnored private var lastSaid: [String: TimeInterval] = [:]
    @ObservationIgnored private var lastTickSound: TimeInterval = 0
    @ObservationIgnored private var lastWarnSound: TimeInterval = 0
    @ObservationIgnored private var lastDoneCells = 0

    init(plan: HaircutPlan, surface: HeadSurface, source: CutterSource, practice: Bool) {
        self.plan = plan
        self.practice = practice
        self.source = source
        self.locator = HeadSpotLocator(surface: surface)
        self.need = plan.longest
        source.onTick = { [weak self] tick in self?.tick(tick) }
    }

    func start() {
        guard !running else { return }
        running = true
        started = Date()
        commander.reset()
        sounds.start()
        source.start()
        say("Starting. Press the cutter flat on your head and move slowly.", key: "start", force: true)
    }

    /// Leaves the cutting screen: guard to the style's longest length, then stop.
    func end() {
        guard running else { return }
        running = false
        source.setGuard(source.limits.clamp(plan.longest))
        source.stop()
        sounds.stop()
    }

    func stopNow() {
        stopPressed = true
        source.stopCutter()
        sounds.play(.warning)
    }

    func setPaused(_ on: Bool) {
        paused = on
        if on {
            commander.reset()
            source.setGuard(source.limits.clamp(plan.longest))
            say("Paused.", key: "paused", force: true)
        } else {
            say("Resuming.", key: "resume", force: true)
        }
    }

    /// Clears a STOP (after the user cleared the fault on the cutter).
    func clearStop() {
        stopPressed = false
        commander.reset()
    }

    /// Back to cutting after the summary, keeping what's done.
    func touchUp() {
        suggestFinish = false
        if paused { setPaused(false) }
    }

    // MARK: The loop

    private func tick(_ t: SourceTick) {
        guard running else { return }
        let now = t.sample.time
        let dt = lastTime.map { min(max(now - $0, 0), 0.1) } ?? 0
        lastTime = now
        let limits = source.limits

        let located = t.sample.faceTracked ? locator.locate(t.sample.input) : nil
        var wanted = planner.target(for: located, plan: plan, limits: limits)
        let stopReason = stopPressed ? "STOP was pressed. Clear it on the cutter to go on." : t.stopReason
        if paused || stopReason != nil { wanted = limits.clamp(plan.longest) }

        if stopReason == nil, let g = commander.next(need: wanted, boardTarget: t.boardTarget, limits: limits, now: now) {
            source.setGuard(g)
        }

        let newState = gate.state(CutGateInput(stopReason: stopReason, paused: paused,
                                               faceTracked: t.sample.faceTracked, located: located,
                                               seated: t.sample.input.seated, guardNow: t.guardNow, need: wanted))
        if newState.isCutting, let located {
            let finished = coverage.add(located.spot, dt: dt)
            cutSeconds = coverage.cutTime
            for a in finished { say("\(a.title) done.", key: "done-\(a.rawValue)", force: true) }
            if !finished.isEmpty { sounds.play(.done) }
        }

        publish(state: newState, located: located, guardNow: t.guardNow, need: wanted)
        cues(for: newState, now: now)
        source.sessionState(newState)
    }

    private func publish(state newState: CutState, located: LocatedSpot?, guardNow g: Double?, need n: Double) {
        if state != newState { state = newState }
        // Round what's shown so the screen doesn't redraw for invisible changes.
        let s = located.map { Spot(yaw: ($0.spot.yaw).rounded(), pitch: ($0.spot.pitch).rounded()) }
        if spot != s { spot = s }
        let sig = located.map { ($0.sigmaDeg * 2).rounded() / 2 } ?? 0
        if sigmaDeg != sig { sigmaDeg = sig }
        let gn = g.map { ($0 * 10).rounded() / 10 }
        if guardNow != gn { guardNow = gn }
        let nn = (n * 10).rounded() / 10
        if need != nn { need = nn }
        let a = located.map { CoverageArea.of($0.spot) }
        if area != a { area = a }
        let doneCells = coverage.cells.indices.filter(coverage.isCellDone).count
        if doneCells != lastDoneCells {
            // a soft tick for newly cut patches (at most 4 a second)
            let now = ProcessInfo.processInfo.systemUptime
            if doneCells > lastDoneCells, now - lastTickSound > 0.25 {
                lastTickSound = now
                play(.tick)
            }
            lastDoneCells = doneCells
            coverageVersion += 1
            coverageFraction = coverage.fraction
            nextArea = coverage.next
            if coverageFraction >= 0.97 && !suggestFinish {
                suggestFinish = true
                say("Looks done. Finish, or keep going for a touch-up.", key: "finish", force: true)
            }
        }
    }

    // MARK: Sounds and voice

    /// Sounds mean what they meant during the scan: a soft tick = good (a new patch cut), a low
    /// beep = slow down / adjust. Spoken prompts for things that need a change of action.
    private func cues(for s: CutState, now: TimeInterval) {
        switch s {
        case .lift:
            if now - lastWarnSound > 0.35 { lastWarnSound = now; play(.warning) }
        case .wait:
            if now - lastWarnSound > 0.8 { lastWarnSound = now; play(.warning) }
        default: break
        }
        // Spoken: only states that need the user to do something different.
        let key: String?
        switch s {
        case .lift: key = "lift"
        case .faceLost: key = "face"
        case .unsure: key = "unsure"
        case .outside: key = "outside"
        case .stopped: key = "stopped"
        case .cut: key = area.map { "area-\($0.rawValue)" }
        default: key = nil
        }
        guard let key else { candidate = nil; return }
        if candidate?.key != key { candidate = (key, now) }
        // Lift is urgent: say it at once. Others must last a moment (no chatter at an edge).
        let delay = key == "lift" || key == "stopped" ? 0 : 0.8
        guard let c = candidate, now - c.since >= delay else { return }
        let text: String
        switch s {
        case .lift: text = "Lift the cutter."
        case .faceLost: text = "Face the phone."
        case .unsure: text = "Show the cutter to the camera."
        case .outside: text = "Not here. Move up onto the hair."
        case .stopped: text = "Stopped."
        case .cut: text = area?.title ?? ""
        default: text = ""
        }
        say(text, key: key, now: now)
    }

    private func play(_ cue: ScanSounds.Cue) {
        guard voiceOn else { return }
        sounds.play(cue)
    }

    private func say(_ text: String, key: String, now: TimeInterval? = nil, force: Bool = false) {
        guard voiceOn, !text.isEmpty else { return }
        let t = now ?? ProcessInfo.processInfo.systemUptime
        if !force, let last = lastSaid[key], t - last < 8 { return }
        lastSaid[key] = t
        sounds.say(text)
    }
}

// MARK: - The real cutter: ARKit + Bluetooth

@MainActor
final class LiveCutterSource: CutterSource {
    var onTick: ((SourceTick) -> Void)?
    private let tracker: CutterTracker
    private let link: CutterLink
    private var previousOnFrame: ((TrackSample) -> Void)?

    init(tracker: CutterTracker, link: CutterLink) {
        self.tracker = tracker
        self.link = link
    }

    var limits: GuardLimits {
        guard let gs = link.guardStatus else { return GuardLimits.fromBoard(hallMode: true, trigLen: 15.1) }
        return GuardLimits(min: max(gs.shortestMm, GuardRange.min), max: GuardRange.max)
    }

    func start() {
        tracker.link = link
        tracker.onFrame = { [weak self] sample in self?.frame(sample) }
        tracker.start()
    }

    func stop() {
        tracker.onFrame = nil
    }

    func setGuard(_ mm: Double) { link.setGuard(mm) }
    func stopCutter() { link.stop() }
    func sessionState(_ state: CutState) {}

    private func frame(_ sample: TrackSample) {
        onTick?(SourceTick(sample: sample, guardNow: link.status?.guardMm, boardTarget: link.status?.targetMm,
                           stopReason: stopReason))
    }

    private var stopReason: String? {
        guard link.phase == .connected else { return "The cutter's Bluetooth link was lost. It reconnects by itself when it's back in range." }
        guard let s = link.status, let at = link.statusUptime,
              ProcessInfo.processInfo.systemUptime - at < 0.5 else { return "No news from the cutter for half a second." }
        if s.isFault { return "The cutter stopped (\(link.lastFault ?? "fault")). Clear it on the Ready screen." }
        if link.needsHome || !s.homed { return "The guard needs homing. Lift the cutter off your head and home it again." }
        if !s.zeroMeasured { return "The guard's zero length isn't measured yet (BarBot app, Guard tab, TRIGLEN)." }
        return nil
    }
}

// MARK: - Practice: a pretend cutter and guard

/// Moves a pretend cutter over the head in bands from the crown down, pressed on the head, and a
/// pretend guard that acts like the real one (about 5 mm/s, ignores changes under 0.5 mm). The
/// pretend user follows the coaching: holds still on "Wait" and "Lift".
@MainActor
final class PracticeCutterSource: CutterSource {
    var onTick: ((SourceTick) -> Void)?
    let limits = GuardLimits.fromBoard(hallMode: true, trigLen: 15.1)

    private let surface: HeadSurface
    private var task: Task<Void, Never>?
    private var guardMM = GuardRange.max
    private var target = GuardRange.max
    private var state: CutState = .noSpot
    private var stopped = false
    private static let guardSpeed = 5.0      // mm/s, like the D2.2 screw drive
    private static let moveSpeed = 20.0      // degrees of yaw per second

    init(surface: HeadSurface) {
        self.surface = surface
    }

    func setGuard(_ mm: Double) {
        let v = limits.clamp(mm)
        if abs(v - target) >= 0.5 { target = v }
    }

    func stopCutter() { stopped = true }
    func sessionState(_ state: CutState) { self.state = state }

    func start() {
        stop()
        stopped = false
        task = Task { [weak self] in
            let dt = 1.0 / 30
            let bands: [Double] = [12, 30, 45, 58, 70, 82, 94, 102]
            var t = ProcessInfo.processInfo.systemUptime
            for (n, pitch) in bands.enumerated() {
                let forward = n.isMultiple(of: 2)
                var yaw = forward ? -175.0 : 175.0
                while forward ? yaw <= 175 : yaw >= -175 {
                    guard let self, !Task.isCancelled else { return }
                    let inZone = GuardMap.inCutZone(yaw: yaw, pitch: pitch)
                    // a little wobble, like a hand
                    let wobble = sin(t * 2.3) * 2
                    let s = Spot(yaw: yaw, pitch: max(0, pitch + wobble))
                    self.step(spot: s, seated: inZone, dt: dt, time: t)
                    try? await Task.sleep(for: .milliseconds(33))
                    t += dt
                    let hold = self.state == .wait || self.state == .lift || self.stopped
                    let speed = inZone ? Self.moveSpeed : Self.moveSpeed * 4
                    if !hold { yaw += (forward ? 1 : -1) * speed * dt }
                }
            }
            // Done: back in the air.
            self?.step(spot: Spot(yaw: 0, pitch: 20), seated: false, dt: dt, time: t)
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func step(spot: Spot, seated: Bool, dt: Double, time: Double) {
        if !stopped {
            let diff = target - guardMM
            guardMM += max(-Self.guardSpeed * dt, min(Self.guardSpeed * dt, diff))
        }
        let d = spot.direction
        let input = LocatorInput(guardPoint: surface.center + d * surface.meanRadius, positionSigma: 0.003,
                                 intoScalp: -d, rotationSigmaDeg: 2, padsPressed: seated ? 3 : 0)
        onTick?(SourceTick(sample: TrackSample(time: time, faceTracked: true, input: input, tagsFresh: true),
                           guardNow: guardMM, boardTarget: target,
                           stopReason: stopped ? "STOP was pressed." : nil))
    }
}
