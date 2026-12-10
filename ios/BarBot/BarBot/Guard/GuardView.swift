//
//  GuardView.swift
//  BarBot
//
//  The Guard tab: control and test the guard length over Bluetooth (the team's guard
//  controller, now in firmware/hairbarbot_handheld). Live length and controller step,
//  lengths in 1/4" steps or any mm value, HOME / ZERO / STOP, manual homing as a fallback,
//  setup (counts per mm, slack, Hall sensor) and the two guard tests (GuardTests.swift).
//
//  Every length change on the board ends with an outward move, so the slack between nut
//  and guard doesn't end up in the length: with the Hall sensor it zeroes at the trigger
//  first; without it, a shorter length goes in past the target, then out.
//

import SwiftUI

struct GuardView: View {
    @Environment(CutterLink.self) private var link
    @State private var lengthMm = 25.4
    @State private var countsPerMm = ""
    @State private var backlash = ""
    @State private var triggerLength = ""
    @State private var runner = GuardTestRunner()
    @State private var moves = "5 5 5 -3 -3 4 4"
    @State private var lengths = "25.4 19.05 31.75 25.4 19.05 31.75"
    @State private var measurement = ""
    @State private var showManualHoming = false

    var body: some View {
        NavigationStack {
            List {
                if link.phase != .connected {
                    Section {
                        Label("Not connected. Connect to the cutter in the Cutter tab.",
                              systemImage: "antenna.radiowaves.left.and.right.slash")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    statusSection
                    lengthSection
                    homeSection
                    testSection
                    setupSection
                    repliesSection
                }
            }
            .navigationTitle("Guard")
            .safeAreaInset(edge: .bottom) {
                if link.phase == .connected { stopButton }
            }
            .onChange(of: link.lastReply?.count) {
                if let line = link.lastReply?.line { runner.handle(line) }
            }
        }
    }

    private var state: Int { link.status?.state ?? -1 }
    private var ready: Bool { state == 0 || state == 2 }   // not busy, no fault

    // MARK: Status

    private var statusSection: some View {
        Section("Guard now") {
            if let s = link.status {
                HStack(alignment: .firstTextBaseline) {
                    Text(String(format: "%.2f mm", s.guardMm))
                        .font(.largeTitle.bold())
                        .monospacedDigit()
                    Text(GuardLength.inchLabel(s.guardMm)).font(.title3).foregroundStyle(.secondary)
                    Spacer()
                    VStack(alignment: .trailing) {
                        Text("target").font(.caption).foregroundStyle(.secondary)
                        Text(String(format: "%.2f mm", s.targetMm)).monospacedDigit()
                    }
                }
                GuardGauge(length: s.guardMm, target: s.targetMm)
                    .frame(height: 28)
                row("State", s.stateName, color: s.isFault ? .red : (s.state == 2 ? .green : .primary))
                if let fault = link.lastFault { row("Last fault", fault, color: .red) }
                if let g = link.guardStatus {
                    row("Step", g.step)
                    row("Hall sensor", String(format: "%.0f mV%@", g.hallMillivolts, g.hallMode ? "" : " (not used)"))
                    row("Counts per mm", String(format: "%.1f", g.countsPerMm))
                    row("Slack (backlash)", String(format: "%.2f mm", g.backlashMm))
                    if g.hallMode { row("Trigger length", String(format: "%.2f mm", g.triggerLengthMm)) }
                }
                HStack(spacing: 16) {
                    light("Homed", s.homed)
                    light("Zeroed", s.zeroed)
                    light("Motor on", s.motorPowered)
                    light("Hall mode", link.guardStatus?.hallMode ?? false)
                }
                .padding(.vertical, 4)
            } else {
                Text("Waiting for status…").foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Length

    private var lengthSection: some View {
        Section {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64))], spacing: 8) {
                ForEach(GuardLength.presets, id: \.self) { mm in
                    Button(GuardLength.inchLabel(mm)) {
                        lengthMm = mm
                        link.send(String(format: "L %.2f", mm))
                    }
                    .buttonStyle(.bordered)
                    .disabled(state == 4)
                }
            }
            .padding(.vertical, 4)
            VStack(alignment: .leading) {
                HStack {
                    Text(String(format: "%.2f mm", lengthMm)).monospacedDigit()
                    Text(GuardLength.inchLabel(lengthMm)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Go") { link.send(String(format: "L %.2f", lengthMm)) }
                        .buttonStyle(.borderedProminent)
                        .disabled(state == 4)
                }
                Slider(value: $lengthMm, in: GuardLength.softMin...GuardLength.max, step: 0.05)
            }
        } header: {
            Text("Set length")
        } footer: {
            Text("HOME first. Shorter than now: it goes in past the length, then out, so the last move is always outward. No re-zero between lengths. Hall mode: the shortest length is the zero + 0.5 mm (the guard never goes in to where the Hall switches on). Sent while it's moving: it goes there next.")
        }
    }

    // MARK: Home / zero / manual homing

    private var homeSection: some View {
        Section {
            Button("Home (HOME)") { link.send("HOME") }
                .disabled(state == 4)
            Button("Home on the hard stop (HOME STOP)") { link.send("HOME STOP") }
                .disabled(state == 4)
            if link.guardStatus?.hallMode == true {
                Button("Zero at the Hall trigger (ZERO)") { link.send("ZERO") }
                    .disabled(!ready)
            }
            Button("Clear fault (R)") { link.reset() }
                .disabled(state != 4)
            DisclosureGroup("Manual homing (fallback)", isExpanded: $showManualHoming) {
                if link.guardStatus?.step == "MANUAL" {
                    HStack {
                        jog("In 1", -1)
                        jog("In 0.1", -0.1)
                        jog("Out 0.1", 0.1)
                        jog("Out 1", 1)
                    }
                    Button("The guard is at 1/2\" now (H 1)") { link.send("H 1") }.bold()
                    Button("Cancel (H 0)", role: .cancel) { link.send("H 0") }
                } else {
                    Button("Start manual homing (H M)") { link.send("H M") }
                        .disabled(!ready)
                    Text("Only if HOME can't find the hard stop. Jog until the guard is at its shortest, then confirm.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Home")
        } footer: {
            Text("Hall mode: HOME goes in until the Hall sees the magnet, then out until it lets go (the zero). It never touches the hard stop and is refused while a force pad is pressed (lift the cutter). Needed once after every power-up, and again after EVT REHOME (the Hall saw the magnet where the encoder said it couldn't be). HOME STOP always uses the hard stop: 1 mm out, creep in at low power, back off to 12.9 mm.")
        }
    }

    private func jog(_ title: String, _ mm: Double) -> some View {
        Button(title) { link.send(String(format: "J %.1f", mm)) }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
    }

    // MARK: Tests

    private var testSection: some View {
        Section {
            switch runner.phase {
            case .waiting(let text):
                HStack {
                    ProgressView()
                    Text(text)
                    Spacer()
                    Button("Stop", role: .destructive) { runner.cancel() }
                }
            case .measure(let prompt):
                Text(prompt).font(.subheadline)
                HStack {
                    TextField("mm, e.g. 17.85", text: $measurement)
                        .keyboardType(.decimalPad)
                    Button("OK") { submitMeasurement() }
                        .buttonStyle(.borderedProminent)
                        .disabled(Double(measurement.replacingOccurrences(of: ",", with: ".")) == nil)
                    Button("Skip") { measurement = ""; runner.submit(nil) }
                }
                Button("End test", role: .destructive) { runner.cancel() }
            default:
                VStack(alignment: .leading) {
                    Text("Displacement test (MOVE, encoder only)").font(.subheadline.bold())
                    TextField("Moves in mm, e.g. 5 5 -3 4", text: $moves)
                        .keyboardType(.numbersAndPunctuation)
                    Button("Start: home, then move") {
                        runner.startDisplacement(moves: numbers(moves), link: link)
                    }
                    .disabled(!ready || numbers(moves).isEmpty)
                }
                VStack(alignment: .leading) {
                    Text("Length sequence (L, full length change)").font(.subheadline.bold())
                    TextField("Lengths in mm, e.g. 25.4 19.05", text: $lengths)
                        .keyboardType(.numbersAndPunctuation)
                    Button("Start sequence") {
                        runner.startSequence(lengths: numbers(lengths), link: link)
                    }
                    .disabled(!ready || numbers(lengths).isEmpty)
                }
            }
            if case .failed(let why) = runner.phase {
                Text(why).foregroundStyle(.orange)
            }
            if !runner.rows.isEmpty { resultsTable }
            ForEach(runner.summary, id: \.self) { Text($0).font(.caption) }
            if let b = runner.suggestedBacklash, !runner.isRunning {
                Button(String(format: "Use backlash %.2f mm (BACKLASH)", b)) {
                    link.send(String(format: "BACKLASH %.2f", b))
                }
            }
            if let k = runner.suggestedCountsPerMm, !runner.isRunning {
                Button(String(format: "Use %.0f counts per mm (K)", k)) { link.send(String(format: "K %.0f", k)) }
            }
            if let file = runner.savedFile {
                Text("Saved to Files → BarBot → TrackLogs → \(file)").font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Tests (calipers)")
        } footer: {
            Text("Measure the guard the same way every time (same spot, same jaws, don't push the guard). The play estimate needs moves in both directions.")
        }
    }

    private var resultsTable: some View {
        VStack(alignment: .leading, spacing: 2) {
            let displacement = runner.kind == .displacement
            Text(displacement ? "  #   asked  encoder measured   moved   error" : "  #   asked  board   measured   error")
                .font(.caption2.monospaced()).foregroundStyle(.secondary)
            ForEach(runner.rows) { r in
                let line = displacement
                    ? String(format: "%3d %+7.2f %+7.3f %7@ %7@ %7@%@", r.id, r.asked, r.encoder, opt(r.measured, "%.2f"),
                             opt(r.measuredMove, "%+.3f"), opt(r.error, "%+.3f"), r.reversal ? " ↺" : "")
                    : String(format: "%3d %7.2f %7.2f %7@ %7@", r.id, r.asked, r.encoder, opt(r.measured, "%.2f"),
                             opt(r.error, "%+.3f"))
                Text(line).font(.caption2.monospaced())
            }
        }
    }

    private func opt(_ v: Double?, _ format: String) -> String {
        v.map { String(format: format, $0) } ?? "?"
    }

    private func numbers(_ text: String) -> [Double] {
        text.replacingOccurrences(of: ",", with: " ").split(separator: " ").compactMap { Double($0) }
    }

    private func submitMeasurement() {
        guard let v = Double(measurement.replacingOccurrences(of: ",", with: ".")) else { return }
        measurement = ""
        runner.submit(v)
    }

    // MARK: Setup

    private var setupSection: some View {
        Section {
            HStack {
                TextField("Counts per mm (1178)", text: $countsPerMm).keyboardType(.decimalPad)
                Button("Set (K)") { link.send("K \(countsPerMm)") }.disabled(Double(countsPerMm) == nil || !ready)
            }
            HStack {
                TextField("Slack / backlash, mm", text: $backlash).keyboardType(.decimalPad)
                Button("Set") { link.send("BACKLASH \(backlash)") }.disabled(Double(backlash) == nil || !ready)
            }
            Toggle("Use the Hall sensor (HALLMODE)", isOn: Binding(
                get: { link.guardStatus?.hallMode ?? false },
                set: { link.send("HALLMODE \($0 ? 1 : 0)") }))
                .disabled(!ready)
            if link.guardStatus?.hallMode == true {
                HStack {
                    TextField("Guard length now, right after HOME, mm", text: $triggerLength).keyboardType(.decimalPad)
                    Button("Set (TRIGLEN)") { link.send("TRIGLEN \(triggerLength)") }
                        .disabled(Double(triggerLength) == nil)
                    Button("Auto") { link.send("TRIGLEN AUTO") }
                }
            }
            Button("Print status (STATUS)") { link.send("STATUS") }
        } header: {
            Text("Setup (saved on the board)")
        } footer: {
            Text("Counts per mm: 1178 was measured with calipers (844 counts per screw turn, 0.716 mm per turn). The displacement test suggests a correction and the slack.\n\nHall sensor (IO35, on by default): once per build, HOME, measure the guard with calipers without moving it, and set TRIGLEN. Until then the board refuses G lengths from the PC app (L still works).")
        }
    }

    // MARK: Replies

    private var repliesSection: some View {
        Section("Board replies") {
            let lines = link.log.filter { !$0.contains("> ") }.suffix(8)
            if lines.isEmpty {
                Text("No messages yet").foregroundStyle(.secondary)
            } else {
                ForEach(Array(lines.reversed().enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .foregroundStyle(line.contains("FAULT") || line.contains("ERR") ? .red : .primary)
                }
            }
        }
    }

    // MARK: Small pieces

    private var stopButton: some View {
        Button {
            if runner.isRunning { runner.cancel() } else { link.stop() }
        } label: {
            Text("STOP")
                .font(.title2.bold())
                .frame(maxWidth: .infinity, minHeight: 56)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func row(_ title: String, _ value: String, color: Color = .primary) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(color).monospacedDigit()
        }
    }

    private func light(_ title: String, _ on: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(on ? Color.green : Color.secondary.opacity(0.3)).frame(width: 10, height: 10)
            Text(title).font(.caption)
        }
    }
}

/// A bar from 1/2" to 1-3/4": filled to the guard length now, with a tick at the target.
struct GuardGauge: View {
    var length: Double
    var target: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2)).frame(height: 12)
                Capsule().fill(Color.accentColor).frame(width: max(12, x(length, w)), height: 12)
                ForEach(GuardLength.presets, id: \.self) { mm in
                    Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 1, height: 18).offset(x: x(mm, w))
                }
                Rectangle().fill(Color.primary).frame(width: 3, height: 26).offset(x: x(target, w) - 1.5)
            }
            .frame(maxHeight: .infinity)
        }
        .accessibilityElement()
        .accessibilityLabel(String(format: "Guard %.1f millimeters, target %.1f", length, target))
    }

    /// Position along the bar (points) for a length (mm).
    private func x(_ mm: Double, _ width: Double) -> Double {
        (min(max(mm, GuardLength.min), GuardLength.max) - GuardLength.min) / (GuardLength.max - GuardLength.min) * width
    }
}

#Preview {
    GuardView().environment(CutterLink())
}
