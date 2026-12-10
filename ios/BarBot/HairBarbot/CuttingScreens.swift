//
//  CuttingScreens.swift
//  HairBarbot
//
//  3c. Ready: a checklist (cutter connected, set up, guard homed, face lined up) and Start.
//  3d. Cutting: the haircut itself, for one person cutting their own hair with the phone on its
//      stand in front of them, like a mirror. One big answer at the top ("Cut here", "Lift the
//      cutter"...), the head as in a mirror with the cut areas hatched, the guard length in large
//      type, progress, and STOP always at the bottom.
//  3e. Summary: what's done, time, Touch up or Back to Home.
//
//  Look: design/style-guide.md. Red only for STOP and "Stopped".
//

import CutterFusion
import HaircutControl
import SwiftUI

// MARK: - 3c. Ready

struct ReadyScreen: View {
    let person: String
    let plan: HaircutPlan
    @Binding var path: [Route]
    @Environment(CutterLink.self) private var link
    @Environment(CutterTracker.self) private var tracker
    @Environment(HeadStore.self) private var heads
    @State private var confirmingHome = false
    @State private var homeMessage: String?
    @State private var homeSentAt: Int?

    private var head: SavedHead? { heads.heads.first { $0.name == person } }
    private var limits: GuardLimits {
        guard let gs = link.guardStatus else { return GuardLimits.fromBoard(hallMode: true, trigLen: 15.1) }
        return GuardLimits(min: max(gs.shortestMm, GuardRange.min), max: GuardRange.max)
    }
    /// The style as the cutter can cut it today (nothing shorter than its shortest length).
    private var cutPlan: HaircutPlan { plan.raised(toAtLeast: limits.min) }

    private var connected: Bool { link.phase == .connected && link.status != nil }
    private var zeroMeasured: Bool { link.status?.zeroMeasured ?? false }
    private var sensorReady: Bool { tracker.mount.isCalibrated }
    private var homed: Bool {
        guard let s = link.status else { return false }
        return s.homed && !link.needsHome && !s.isFault
    }
    private var linedUp: Bool { head?.lineUp != nil }
    private var ready: Bool { connected && zeroMeasured && sensorReady && homed && linedUp }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        IconRow(systemImage: "person.crop.circle", title: person, detail: "Head scan saved")
                        Divider().overlay(Color.brand.line)
                        IconRow(systemImage: "scissors", title: plan.name, detail: cutPlan.summary)
                    }
                    .brandCard(padding: 20)

                    CutterCard()

                    if let s = link.status, s.isFault {
                        faultCard
                    }

                    checklist

                    if plan.shortest < limits.min - 0.05 {
                        Label {
                            Text("The shortest your cutter can do today is about \(GuardRange.cm(limits.min)) cm, so the shortest parts of this style will be cut at \(GuardRange.cm(limits.min)) cm.")
                        } icon: {
                            Image(systemName: "info.circle")
                                .foregroundStyle(Color.brand.primary)
                        }
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.ink)
                        .brandCard()
                    }

                    Button("Practice without the cutter") {
                        path.append(.cutting(person: person, plan: cutPlan, practice: true))
                    }
                    .font(.headline)
                    .foregroundStyle(Color.brand.primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .padding(16)
            }
            VStack(spacing: 10) {
                Button("Start Haircut") {
                    path.append(.cutting(person: person, plan: cutPlan, practice: false))
                }
                .buttonStyle(.brandPrimary)
                .disabled(!ready)
                // Homing moves the guard, so STOP is on screen whenever the cutter is connected.
                if link.phase == .connected {
                    StopButton { link.stop() }
                }
            }
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Ready")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Lift the cutter off your head", isPresented: $confirmingHome, titleVisibility: .visible) {
            Button("It's lifted. Home the guard") {
                homeMessage = nil
                homeSentAt = link.lastEvent?.count ?? 0
                link.send("HOME")
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The guard moves in to find its zero, then back out. Keep the cutter in the air until it's done.")
        }
        .onChange(of: link.lastEvent?.count) { _, _ in
            // Show the cutter's answer to HOME (an ERR such as "lift the cutter off the head first").
            guard homeSentAt != nil, let e = link.lastEvent?.event else { return }
            switch e {
            case .error(let text): homeMessage = text.prefix(1).uppercased() + text.dropFirst() + "."
            case .homed: homeMessage = nil; homeSentAt = nil
            default: break
            }
        }
    }

    private var checklist: some View {
        VStack(alignment: .leading, spacing: 14) {
            CheckRow(done: connected, title: "Cutter connected",
                     detail: connected ? "Over Bluetooth" : "Turn the cutter on, then Connect above.")
            Divider().overlay(Color.brand.line)
            CheckRow(done: zeroMeasured && sensorReady, title: "Cutter set up",
                     detail: !connected ? "Connect the cutter first."
                        : !zeroMeasured ? "The guard's zero length needs measuring once (BarBot app, Guard tab)."
                        : sensorReady ? "Motion sensor set up" : "Set up the motion sensor once (about a minute).") {
                if connected && !sensorReady {
                    Button("Set Up") { path.append(.cutterSetup) }
                        .font(.headline).foregroundStyle(Color.brand.primary).buttonStyle(.plain)
                }
            }
            Divider().overlay(Color.brand.line)
            CheckRow(done: homed, title: "Guard homed",
                     detail: homeMessage ?? (homed ? "Zeroed on its sensor"
                        : link.status?.isBusy == true ? "Homing…"
                        : "The guard finds its zero. Do this with the cutter off your head.")) {
                if connected && !homed && !(link.status?.isFault ?? false) && !(link.status?.isBusy ?? false) {
                    Button("Home") { confirmingHome = true }
                        .font(.headline).foregroundStyle(Color.brand.primary).buttonStyle(.plain)
                }
            }
            Divider().overlay(Color.brand.line)
            CheckRow(done: linedUp, title: "Face lined up",
                     detail: linedUp ? "The phone knows where \(person)'s head is." : "Look at the phone for a few seconds.") {
                Button(linedUp ? "Redo" : "Line Up") { path.append(.lineUp(person: person)) }
                    .font(.headline).foregroundStyle(Color.brand.primary).buttonStyle(.plain)
            }
        }
        .brandCard(padding: 20)
    }

    /// Shown when the cutter stopped itself (a fault) or STOP was pressed.
    private var faultCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("The cutter stopped", systemImage: "exclamationmark.octagon")
                .font(.headline)
                .foregroundStyle(Color.brand.stop)
            Text(link.lastFault.map { "Reason: \($0)" } ?? "STOP was pressed, or the cutter found a problem.")
                .font(.subheadline)
                .foregroundStyle(Color.brand.ink)
            Text("Fix the cause first (for a Hall fault: check the sensor's wires and that the magnet passes 1–3 mm from it), then clear it.")
                .font(.subheadline)
                .foregroundStyle(Color.brand.muted)
            Button("Clear") { link.reset() }
                .font(.headline)
                .foregroundStyle(Color.brand.primary)
                .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandCard(padding: 20)
    }
}

/// A checklist row: done (green check) or to do (empty circle), with an optional action.
struct CheckRow<Trailing: View>: View {
    let done: Bool
    let title: String
    let detail: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(done ? Color.brand.ok : Color.brand.muted)
                .frame(width: 28)
                .accessibilityLabel(done ? "Done" : "To do")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.brand.ink)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            trailing()
        }
        .accessibilityElement(children: .combine)
    }
}

extension CheckRow where Trailing == EmptyView {
    init(done: Bool, title: String, detail: String) {
        self.init(done: done, title: title, detail: detail, trailing: { EmptyView() })
    }
}

// MARK: - 3d. Cutting

struct CuttingScreen: View {
    let person: String
    let plan: HaircutPlan
    /// Practice: a pretend cutter and guard, same screen and logic.
    let practice: Bool
    @Binding var path: [Route]
    @Environment(HeadStore.self) private var heads
    @Environment(CutterLink.self) private var link
    @Environment(CutterTracker.self) private var tracker
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("cutVoiceOn") private var voiceOn = true
    @State private var session: HaircutSession?
    @State private var mesh: HeadMesh?
    @State private var loadError: String?
    @State private var showingSummary = false

    var body: some View {
        Group {
            if let session, let mesh {
                cutting(session, mesh: mesh)
            } else if let loadError {
                Label(loadError, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Color.brand.ink)
                    .padding(24)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .brandBackground()
        .navigationTitle(practice ? "Practice" : plan.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    voiceOn.toggle()
                    session?.voiceOn = voiceOn
                } label: {
                    Image(systemName: voiceOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .foregroundStyle(Color.brand.primary)
                }
                .accessibilityLabel(voiceOn ? "Sounds and voice on" : "Sounds and voice off")
            }
        }
        .task { await begin() }
        .onDisappear {
            session?.end()
            tracker.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the app pauses: the guard goes to the style's longest length.
            if phase != .active, let session, !session.paused { session.setPaused(true) }
        }
        .sheet(isPresented: $showingSummary) {
            if let session, let mesh {
                SummarySheet(session: session, mesh: mesh, onTouchUp: {
                    showingSummary = false
                    session.touchUp()
                }, onHome: {
                    showingSummary = false
                    session.end()
                    path.removeAll()
                })
                .interactiveDismissDisabled()
            }
        }
    }

    private func begin() async {
        guard session == nil else { return }
        guard let head = heads.heads.first(where: { $0.name == person }) else {
            loadError = "\(person)'s head scan wasn't found."
            return
        }
        guard let mesh = await loadHeadMesh(person, from: heads) else {
            loadError = "\(person)'s head couldn't be loaded."
            return
        }
        let surface = await Task.detached(priority: .userInitiated) {
            HeadSurface(vertices: mesh.vertices, triangles: mesh.triangles)
        }.value
        let source: CutterSource
        if practice {
            source = PracticeCutterSource(surface: surface)
        } else {
            tracker.setHead(head)
            source = LiveCutterSource(tracker: tracker, link: link)
        }
        let s = HaircutSession(plan: plan, surface: surface, source: source, practice: practice)
        s.voiceOn = voiceOn
        self.mesh = mesh
        session = s
        UIApplication.shared.isIdleTimerDisabled = true
        s.start()
    }

    private func cutting(_ session: HaircutSession, mesh: HeadMesh) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                StatusBanner(state: session.state, area: session.area, onClear: clearAction(session))
                ZStack(alignment: .bottomLeading) {
                    RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                        .fill(Color.brand.surface2)
                    CuttingHeadView(mesh: mesh, plan: session.plan, spot: session.spot,
                                    ringDeg: 12 + session.sigmaDeg, coverage: session.coverage,
                                    coverageVersion: session.coverageVersion, reduceMotion: reduceMotion)
                        .clipShape(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                        .accessibilityLabel("Your head, as in a mirror. Cut areas are striped.")
                    Text("Mirror view")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.brand.muted)
                        .padding(10)
                }
                .frame(maxHeight: .infinity)
                LengthLegend()
                readout(session)
                progress(session)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            bottomButtons(session)
        }
    }

    /// A STOP or fault can be cleared from the banner.
    private func clearAction(_ session: HaircutSession) -> (() -> Void)? {
        guard case .stopped = session.state else { return nil }
        if practice { return { session.clearStop() } }
        guard link.status?.isFault == true else { return nil }
        return {
            link.reset()
            session.clearStop()
        }
    }

    /// "Guard now → style here", in large type, readable at arm's length.
    private func readout(_ session: HaircutSession) -> some View {
        let close = session.guardNow.map { abs($0 - session.need) <= 1 } ?? false
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Guard").font(.subheadline).foregroundStyle(Color.brand.muted)
                Text(session.guardNow.map { "\(GuardRange.cm($0)) cm" } ?? "–")
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.brand.ink)
            }
            Spacer(minLength: 4)
            Image(systemName: close ? "checkmark.circle.fill" : "arrow.right")
                .font(.title.weight(.semibold))
                .foregroundStyle(close ? Color.brand.ok : Color.brand.muted)
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text("Style here").font(.subheadline).foregroundStyle(Color.brand.muted)
                Text("\(GuardRange.cm(session.need)) cm")
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.brand.ink)
            }
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Guard \(session.guardNow.map { GuardRange.cm($0) } ?? "unknown") centimeters, style here \(GuardRange.cm(session.need)) centimeters")
    }

    private func progress(_ session: HaircutSession) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: session.coverageFraction)
                .tint(Color.brand.primary)
            HStack {
                Text("\(Int((session.coverageFraction * 100).rounded()))% cut")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.brand.ink)
                Spacer()
                Text(session.nextArea.map { "Next: \($0.title)" } ?? "All areas done")
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.muted)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func bottomButtons(_ session: HaircutSession) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Button(session.paused ? "Resume" : "Pause") { session.setPaused(!session.paused) }
                    .buttonStyle(.brandSecondary)
                Button("Finish") {
                    if !session.paused { session.setPaused(true) }
                    showingSummary = true
                }
                .buttonStyle(session.suggestFinish ? AnyButtonStyle(.brandPrimary) : AnyButtonStyle(.brandSecondary))
            }
            StopButton(hint: practice ? "Stops the pretend guard." : nil) { session.stopNow() }
        }
        .padding(16)
        .background(Color.brand.bg)
    }
}

/// Lets a button switch between the primary and secondary look.
struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

/// The one answer that matters at a glance: words + icon + status color (never color alone).
struct StatusBanner: View {
    let state: CutState
    let area: CoverageArea?
    var onClear: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let stopped = state.tone == .stop
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(stopped ? Color.brand.onStop : toneColor)
                .frame(width: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(state.title)
                        .font(.title2.bold())
                        .foregroundStyle(stopped ? Color.brand.onStop : Color.brand.ink)
                    Spacer(minLength: 6)
                    if let area, state == .cut || state == .wait || state == .lift {
                        Text(area.title)
                            .font(.headline)
                            .foregroundStyle(Color.brand.muted)
                    }
                }
                Text(state.detail)
                    .font(.subheadline)
                    .foregroundStyle(stopped ? Color.brand.onStop : Color.brand.muted)
                    .fixedSize(horizontal: false, vertical: true)
                if let onClear {
                    Button("Clear and go on", action: onClear)
                        .font(.headline)
                        .foregroundStyle(Color.brand.onStop)
                        .underline()
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
        .background(stopped ? Color.brand.stop : Color.brand.surface,
                    in: RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
        .overlay(alignment: .leading) {
            if !stopped {
                // a status stripe on the left edge (the words carry the meaning, the color helps)
                UnevenRoundedRectangle(topLeadingRadius: BrandMetrics.cardRadius,
                                       bottomLeadingRadius: BrandMetrics.cardRadius)
                    .fill(toneColor)
                    .frame(width: 6)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
            .strokeBorder(stopped ? Color.clear : Color.brand.line, lineWidth: BrandMetrics.borderWidth))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: state)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var toneColor: Color {
        switch state.tone {
        case .stop: Color.brand.stop
        case .warn: Color.brand.warn
        case .ok: Color.brand.ok
        case .neutral: Color.brand.primary
        }
    }

    private var icon: String {
        switch state {
        case .stopped: "exclamationmark.octagon.fill"
        case .paused: "pause.circle.fill"
        case .faceLost: "person.crop.circle.badge.questionmark"
        case .unsure: "camera.viewfinder"
        case .noSpot: "scope"
        case .outside: "hand.raised.fill"
        case .lift: "arrow.up.circle.fill"
        case .wait: "hourglass"
        case .place: "hand.point.down.fill"
        case .cut: "checkmark.circle.fill"
        }
    }
}

// MARK: - 3e. Summary

struct SummarySheet: View {
    let session: HaircutSession
    let mesh: HeadMesh
    let onTouchUp: () -> Void
    let onHome: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ZStack {
                        RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                            .fill(Color.brand.surface2)
                        CuttingHeadView(mesh: mesh, plan: session.plan, spot: nil, ringDeg: 12,
                                        coverage: session.coverage, coverageVersion: session.coverageVersion,
                                        reduceMotion: reduceMotion, allowsTurning: true)
                            .clipShape(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                    }
                    .frame(height: 280)
                    Text("Striped = cut. Drag to turn the head and look for plain patches.")
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.muted)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("\(Int((session.coverageFraction * 100).rounded()))% of the head cut")
                                .font(.title3.bold())
                                .foregroundStyle(Color.brand.ink)
                            Spacer()
                            Text(Duration.seconds(Date().timeIntervalSince(session.started))
                                .formatted(.time(pattern: .minuteSecond)))
                                .font(.title3.monospacedDigit())
                                .foregroundStyle(Color.brand.muted)
                        }
                        ForEach(CoverageArea.allCases, id: \.self) { area in
                            let f = session.coverage.fraction(area)
                            HStack {
                                Image(systemName: session.coverage.isDone(area) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(session.coverage.isDone(area) ? Color.brand.ok : Color.brand.muted)
                                    .accessibilityHidden(true)
                                Text(area.title)
                                    .foregroundStyle(Color.brand.ink)
                                Spacer()
                                Text("\(Int((f * 100).rounded()))%")
                                    .monospacedDigit()
                                    .foregroundStyle(Color.brand.muted)
                            }
                            .font(.body)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .brandCard(padding: 18)
                }
                .padding(16)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button("Touch Up", action: onTouchUp)
                        .buttonStyle(.brandSecondary)
                    Button("Back to Home", action: onHome)
                        .buttonStyle(.brandPrimary)
                }
                .padding(16)
                .background(Color.brand.bg)
            }
            .brandBackground()
            .navigationTitle(session.practice ? "Practice done" : "Haircut done")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - STOP

/// The STOP button (style guide): full width, stop color, bold STOP, always reachable while anything can move.
struct StopButton: View {
    /// What STOP does, for VoiceOver. The Rev 3 cutter has no clipper relay: STOP stops the guard,
    /// and the clipper's own switch stops the blade.
    var hint: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text("STOP")
                    .font(.title3.weight(.heavy))
                Text("Stops the guard. Switch the clipper off at its switch.")
                    .font(.caption2.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: BrandMetrics.stopButtonMinHeight)
            .foregroundStyle(Color.brand.onStop)
            .background(Color.brand.stop, in: RoundedRectangle(cornerRadius: BrandMetrics.buttonRadius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("STOP")
        .accessibilityHint(hint ?? "Stops the guard right away. Switch the clipper off at its own switch.")
    }
}
