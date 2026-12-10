//
//  GuardTests.swift
//  BarBot
//
//  The guard tests in the Guard tab, ported from the team's guard scripts
//  (displacement_test.py and the "seq" command of hairbarbot_serial.py):
//
//  - Displacement test: home, measure the guard with calipers, then a list of relative moves
//    ("MOVE d", encoder only). After each move you type the caliper reading. Shows each move's
//    error, and from that the play between nut and guard (how much more a move comes up short
//    right after a direction change) and the counts-per-mm scale.
//  - Length sequence: a list of lengths ("L x", the full zero-then-move-out change). After each
//    one you type the caliper reading. Shows the error and the spread for each length.
//
//  Each run is saved to Documents/TrackLogs/guard-<kind>-<time>.csv (Files → BarBot → TrackLogs).
//

import Foundation
import Observation

/// Guard lengths: limits and inch labels (from the team's hairbarbot_serial.py).
enum GuardLength {
    static let min = 12.7      // 1/2", the hard stop
    static let max = 44.45     // 1-3/4"
    /// Lengths never go nearer the hard stop than this (firmware SOFT_MIN_MM); only HOME STOP touches it.
    static let softMin = 13.2
    /// 3/4" to 1-3/4" in quarter inches (1/2" is HOME).
    static let presets: [Double] = (3...7).map { Double($0) * 6.35 }

    /// 25.4 -> 1", 31.75 -> 1-1/4"; not a 1/4" step -> 1.10".
    /// Any value is safe: zero, negative (board not homed yet) or NaN just show as decimal inches.
    static func inchLabel(_ mm: Double) -> String {
        guard mm.isFinite else { return "–" }
        let q = (mm / 6.35).rounded()
        if mm < 6.0 || abs(mm - q * 6.35) > 0.3 { return String(format: "%.2f\"", mm / 25.4) }
        let quarters = Int(q)
        let whole = quarters / 4, rem = quarters % 4
        let frac = ["", "1/4", "1/2", "3/4"][rem]
        if whole == 0 { return "\(frac)\"" }
        return rem == 0 ? "\(whole)\"" : "\(whole)-\(frac)\""
    }
}

@Observable
final class GuardTestRunner {
    enum Kind: String { case displacement, sequence }

    enum Phase: Equatable {
        case idle
        case waiting(String)          // a command is running on the board
        case measure(String)          // type the caliper reading
        case finished
        case failed(String)
    }

    struct Row: Identifiable {
        let id: Int
        var asked: Double             // displacement: mm moved; sequence: length asked
        var encoder: Double           // displacement: mm moved by the encoder; sequence: guard length reported
        var measured: Double?         // caliper reading
        var measuredMove: Double?     // displacement only
        var error: Double?            // measured - asked (moves or lengths)
        var short: Double?            // displacement: + = came up short of the distance asked
        var drift: Double?            // displacement: from where the asked distances add up to
        var reversal = false          // displacement: first move after a direction change
    }

    private(set) var kind: Kind = .displacement
    private(set) var phase: Phase = .idle
    private(set) var rows: [Row] = []
    private(set) var summary: [String] = []
    /// Suggested settings from the last displacement test (nil when not enough data).
    private(set) var suggestedBacklash: Double?
    private(set) var suggestedCountsPerMm: Double?
    private(set) var savedFile: String?

    var isRunning: Bool {
        switch phase {
        case .waiting, .measure: true
        default: false
        }
    }

    @ObservationIgnored private weak var link: CutterLink?
    @ObservationIgnored private var queue: [Double] = []
    @ObservationIgnored private var current = 0.0             // the move or length now running
    @ObservationIgnored private var expect: [String] = []     // reply prefixes that end the command
    @ObservationIgnored private var movedByEncoder: Double?
    @ObservationIgnored private var reference: Double?        // caliper reading at home (displacement)
    @ObservationIgnored private var previousMeasured: Double?
    @ObservationIgnored private var encoderPosition = GuardLength.min
    @ObservationIgnored private var sumAsked = 0.0
    @ObservationIgnored private var lastDirection = -1                 // homing moved inward
    @ObservationIgnored private var awaitingRow = false
    @ObservationIgnored private var startBacklash = 0.0
    @ObservationIgnored private var startCountsPerMm = 0.0
    @ObservationIgnored private var commandToken = 0

    // MARK: Start / stop

    func startDisplacement(moves: [Double], link: CutterLink) {
        reset(.displacement, link: link)
        queue = moves
        reference = nil
        previousMeasured = nil
        encoderPosition = GuardLength.min
        sumAsked = 0
        lastDirection = -1
        run("HOME", waitingFor: ["DONE"], label: "Homing…")
    }

    func startSequence(lengths: [Double], link: CutterLink) {
        reset(.sequence, link: link)
        queue = lengths
        next()
    }

    func cancel() {
        if isRunning { link?.stop() }
        phase = .failed("Stopped")
        finish()
    }

    private func reset(_ kind: Kind, link: CutterLink) {
        self.kind = kind
        self.link = link
        rows = []
        summary = []
        suggestedBacklash = nil
        suggestedCountsPerMm = nil
        savedFile = nil
        awaitingRow = false
        startBacklash = link.guardStatus?.backlashMm ?? 0
        startCountsPerMm = link.guardStatus?.countsPerMm ?? 0
    }

    // MARK: Board replies (the view forwards every new reply line)

    func handle(_ line: String) {
        guard case .waiting = phase else { return }
        if (line.hasPrefix("ERR") && !line.hasPrefix("ERR IMU")) || line.hasPrefix("FAULT") {
            phase = .failed("Board: \(line)")
            finish()
            return
        }
        if line.hasPrefix("MOVED") {
            let p = line.split(separator: " ")
            if p.count == 3 { movedByEncoder = Double(p[2]) }
        }
        guard expect.contains(where: { line.hasPrefix($0) }) else { return }
        commandFinished()
    }

    private func run(_ command: String, waitingFor: [String], label: String) {
        guard let link, link.phase == .connected else {
            phase = .failed("Not connected")
            finish()
            return
        }
        expect = waitingFor
        movedByEncoder = nil
        phase = .waiting(label)
        commandToken += 1
        let token = commandToken
        link.send(command)
        Task { [weak self] in                    // no answer in 60 s: give up
            try? await Task.sleep(for: .seconds(60))
            guard let self, self.commandToken == token, case .waiting = self.phase else { return }
            self.phase = .failed("No answer to \(command) after 60 s")
            self.finish()
        }
    }

    private func commandFinished() {
        commandToken += 1
        switch kind {
        case .displacement:
            if reference == nil {
                encoderPosition = link?.status?.guardMm ?? GuardLength.min   // HOME ends just off the stop
                phase = .measure(String(format: "Homed (%.2f mm by the encoder). Measure the guard now (mm):", encoderPosition))
                return
            }
            let moved = movedByEncoder ?? current
            encoderPosition += moved
            let direction = current > 0 ? 1 : -1
            let reversal = direction != lastDirection
            lastDirection = direction
            sumAsked += current
            rows.append(Row(id: rows.count + 1, asked: current, encoder: moved, reversal: reversal))
            awaitingRow = true
            phase = .measure(String(format: "Moved %+.2f mm. Measure the guard (mm), or skip:", current))
        case .sequence:
            let reported = link?.status?.guardMm ?? current
            rows.append(Row(id: rows.count + 1, asked: current, encoder: reported))
            awaitingRow = true
            phase = .measure("At \(GuardLength.inchLabel(current)) (\(String(format: "%.2f", current)) mm). Measure it (mm), or skip:")
        }
    }

    /// The caliper reading (nil = skip).
    func submit(_ value: Double?) {
        guard case .measure = phase else { return }
        if kind == .displacement && reference == nil {
            guard let value else { return }          // the reference is needed
            reference = value
            previousMeasured = value
            next()
            return
        }
        if awaitingRow, var row = rows.popLast() {
            awaitingRow = false
            row.measured = value
            if let value {
                switch kind {
                case .displacement:
                    if let prev = previousMeasured {
                        let moved = value - prev
                        row.measuredMove = moved
                        row.error = moved - row.asked
                        row.short = (row.asked - moved) * (row.asked > 0 ? 1 : -1)
                    }
                    if let reference { row.drift = value - (reference + sumAsked) }
                    previousMeasured = value
                case .sequence:
                    row.error = value - row.asked
                }
            } else if kind == .displacement {
                previousMeasured = nil
            }
            rows.append(row)
        }
        next()
    }

    private func next() {
        guard !queue.isEmpty else {
            phase = .finished
            finish()
            return
        }
        current = queue.removeFirst()
        switch kind {
        case .displacement:
            let target = encoderPosition + current
            if target < GuardLength.softMin || target > GuardLength.max {
                summary.append(String(format: "Skipped %+.2f: it would end at %.2f mm", current, target))
                next()
                return
            }
            run(String(format: "MOVE %.3f", current), waitingFor: ["DONE"],
                label: String(format: "Moving %+.2f mm…", current))
        case .sequence:
            run(String(format: "L %.2f", current), waitingFor: ["DONE"],
                label: "Going to \(GuardLength.inchLabel(current))…")
        }
    }

    // MARK: Results

    private func finish() {
        commandToken += 1
        if awaitingRow { awaitingRow = false }
        summary += kind == .displacement ? displacementSummary() : sequenceSummary()
        if !rows.isEmpty { save() }
    }

    private func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(max(v.count, 1)) }

    private func displacementSummary() -> [String] {
        let done = rows.filter { $0.measuredMove != nil }
        guard !done.isEmpty else { return ["No measured moves."] }
        var out: [String] = []
        let errors = done.compactMap(\.error)
        let worst = errors.max { abs($0) < abs($1) } ?? 0
        out.append(String(format: "Error per move: average %+.3f mm, average size %.3f mm, worst %+.3f mm",
                          mean(errors), mean(errors.map(abs)), worst))
        let same = done.filter { !$0.reversal }, reversed = done.filter(\.reversal)
        if !same.isEmpty && !reversed.isEmpty {
            let sSame = mean(same.compactMap(\.short)), sRev = mean(reversed.compactMap(\.short))
            out.append(String(format: "Short by %+.3f mm on average in the same direction, %+.3f mm right after a direction change", sSame, sRev))
            let play = sRev - sSame
            out.append(String(format: "Play between nut and guard: about %.2f mm (backlash setting was %.2f)", play, startBacklash))
            suggestedBacklash = Swift.min(3, Swift.max(0, startBacklash + play))
        }
        let asked = same.map { $0.asked * $0.asked }.reduce(0, +)
        if same.count >= 2, asked > 0 {
            let scale = same.map { ($0.measuredMove ?? 0) * $0.asked }.reduce(0, +) / asked
            out.append(String(format: "Scale: the guard moves %.3f mm per mm asked", scale))
            if startCountsPerMm > 0, abs(scale - 1) > 0.01 { suggestedCountsPerMm = (startCountsPerMm / scale).rounded() }
        }
        if let drift = done.last?.drift {
            out.append(String(format: "Drift: after all moves the guard is %+.3f mm from where the asked distances add up to", drift))
        }
        if errors.contains(where: { abs($0) > 0.3 }) {
            out.append("Errors over 0.3 mm: check the measuring spot first, then friction/binding and the encoder wiring.")
        }
        return out
    }

    private func sequenceSummary() -> [String] {
        let done = rows.filter { $0.error != nil }
        guard !done.isEmpty else { return ["No measured lengths."] }
        var out: [String] = []
        let errors = done.compactMap(\.error)
        out.append(String(format: "Error: average %+.3f mm, average size %.3f mm", mean(errors), mean(errors.map(abs))))
        for length in Set(done.map(\.asked)).sorted() {
            let e = done.filter { $0.asked == length }.compactMap(\.error)
            let spread = (e.max() ?? 0) - (e.min() ?? 0)
            out.append(String(format: "%@ (%.2f mm): %d× average %+.3f mm, spread %.3f mm",
                              GuardLength.inchLabel(length), length, e.count, mean(e), spread))
        }
        return out
    }

    private func save() {
        let folder = URL.documentsDirectory.appending(path: "TrackLogs", directoryHint: .isDirectory)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let name = "guard-\(kind.rawValue)-\(stamp).csv"
        func f(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "" }
        var text = "n,asked,encoder,measured,measured_move,error,short,drift,reversal,backlash_setting,counts_per_mm\n"
        for r in rows {
            text += [String(r.id), f(r.asked), f(r.encoder), f(r.measured), f(r.measuredMove), f(r.error), f(r.short),
                     f(r.drift), r.reversal ? "1" : "0", f(startBacklash), f(startCountsPerMm)].joined(separator: ",") + "\n"
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: folder.appending(path: name), atomically: true, encoding: .utf8)
            savedFile = name
        } catch {
            summary.append("Couldn't save the CSV: \(error.localizedDescription)")
        }
    }
}
