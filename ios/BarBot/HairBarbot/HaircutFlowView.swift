//
//  HaircutFlowView.swift
//  HairBarbot
//
//  Starting a haircut: choose the person, then the style (shown on their own head),
//  then connect and start. The PC controller sets the guard for every spot; the
//  cutting screen follows it live and always shows STOP.
//

import SwiftUI

// MARK: - 3a. Who's getting the haircut?

struct ChoosePersonScreen: View {
    @Binding var path: [Route]
    let onScan: () -> Void
    @Environment(HeadStore.self) private var heads

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose the person whose head was scanned.")
                    .font(.body)
                    .foregroundStyle(Color.brand.muted)
                if heads.heads.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        IconRow(systemImage: "viewfinder",
                                title: "No one scanned yet",
                                detail: "HairBarbot needs a 3D scan of the head before it can cut.")
                        Button("Scan a Head", action: onScan)
                            .buttonStyle(.brandPrimary)
                    }
                    .brandCard(padding: 20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(heads.heads) { head in
                            Button {
                                path.append(.chooseStyle(person: head.name))
                            } label: {
                                PersonRow(head: head)
                            }
                            .buttonStyle(.plain)
                            if head.id != heads.heads.last?.id {
                                Divider().overlay(Color.brand.line)
                            }
                        }
                    }
                    .brandCard(padding: 0)
                }
            }
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Who's getting the haircut?")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 3b. Choose a style

struct ChooseStyleScreen: View {
    let person: String
    @Binding var path: [Route]
    @Environment(HeadStore.self) private var heads
    @State private var plan: HaircutPlan = HaircutStyles.all[0]
    @State private var mesh: HeadMesh?
    @State private var editing = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeadPreviewCard(mesh: mesh, plan: plan, height: 300)

                    Text("Styles")
                        .font(.headline)
                        .foregroundStyle(Color.brand.ink)
                    VStack(spacing: 10) {
                        ForEach(HaircutStyles.all, id: \.key) { style in
                            styleRow(style)
                        }
                        if plan.key == "custom" {
                            styleRow(plan)
                        }
                    }
                    Button {
                        editing = true
                    } label: {
                        Label("Adjust lengths", systemImage: "slider.horizontal.3")
                            .font(.headline)
                            .foregroundStyle(Color.brand.primary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            Button("Continue with \(plan.name)") {
                path.append(.ready(person: person, plan: plan))
            }
            .buttonStyle(.brandPrimary)
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Style for \(person)")
        .navigationBarTitleDisplayMode(.inline)
        .task { mesh = await loadHeadMesh(person, from: heads) }
        .sheet(isPresented: $editing) {
            CustomizeLengthsSheet(plan: $plan, mesh: mesh)
        }
    }

    private func styleRow(_ style: HaircutPlan) -> some View {
        let isSelected = style.key == plan.key
        return Button {
            plan = style
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.brand.primary : Color.brand.muted)
                VStack(alignment: .leading, spacing: 4) {
                    Text(style.name)
                        .font(.headline)
                        .foregroundStyle(Color.brand.ink)
                    Text(style.detail)
                        .font(.subheadline)
                        .foregroundStyle(Color.brand.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(style.summary)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.brand.ink)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.brand.surface, in: RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                .strokeBorder(isSelected ? Color.brand.primary : Color.brand.line,
                              lineWidth: isSelected ? 2 : BrandMetrics.borderWidth))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The head, colored by the style, with the length legend.
struct HeadPreviewCard: View {
    let mesh: HeadMesh?
    let plan: HaircutPlan
    var cutterSpot: (yaw: Double, pitch: Double)?
    var height: CGFloat = 300

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: BrandMetrics.cardRadius)
                    .fill(Color.brand.surface2)
                if let mesh {
                    HaircutHeadView(mesh: mesh, plan: plan, cutterSpot: cutterSpot)
                        .clipShape(RoundedRectangle(cornerRadius: BrandMetrics.cardRadius))
                } else {
                    ProgressView()
                }
            }
            .frame(height: height)
            LengthLegend()
        }
    }
}

/// Set the length for each area, and the fade.
struct CustomizeLengthsSheet: View {
    @Binding var plan: HaircutPlan
    let mesh: HeadMesh?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HaircutPlan = HaircutStyles.all[0]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeadPreviewCard(mesh: mesh, plan: draft, height: 240)
                    VStack(spacing: 14) {
                        ForEach(HeadRegion.allCases, id: \.self) { region in
                            lengthSlider(region.title, value: lengthBinding(region))
                        }
                        Divider().overlay(Color.brand.line)
                        Toggle(isOn: fadeOn) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fade").font(.headline).foregroundStyle(Color.brand.ink)
                                Text("Sides and back get shorter toward the bottom.")
                                    .font(.subheadline).foregroundStyle(Color.brand.muted)
                            }
                        }
                        .tint(Color.brand.primary)
                        if draft.fadeTo != nil {
                            lengthSlider("Fade down to", value: fadeBinding)
                        }
                    }
                    .brandCard(padding: 18)
                }
                .padding(16)
            }
            .brandBackground()
            .navigationTitle("Adjust lengths")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use") {
                        if draft != plan {
                            draft.key = "custom"
                            if !draft.name.hasPrefix("Custom") { draft.name = "Custom (\(plan.name))" }
                            draft.detail = "Your own lengths."
                        }
                        plan = draft
                        dismiss()
                    }
                    .bold()
                }
            }
        }
        .onAppear { draft = plan }
    }

    private func lengthBinding(_ r: HeadRegion) -> Binding<Double> {
        Binding(get: { draft.length(r) }, set: { draft.lengths[r] = $0 })
    }

    private var fadeOn: Binding<Bool> {
        Binding(get: { draft.fadeTo != nil },
                set: { draft.fadeTo = $0 ? GuardRange.min : nil })
    }

    private var fadeBinding: Binding<Double> {
        Binding(get: { draft.fadeTo ?? GuardRange.min }, set: { draft.fadeTo = $0 })
    }

    private func lengthSlider(_ title: String, value: Binding<Double>) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.body).foregroundStyle(Color.brand.ink)
                Spacer()
                Text("\(GuardRange.cm(value.wrappedValue)) cm")
                    .font(.body.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.brand.ink)
            }
            Slider(value: value, in: GuardRange.min...GuardRange.max, step: 0.5)
                .tint(Color.brand.primary)
                .accessibilityLabel(title)
                .accessibilityValue("\(GuardRange.cm(value.wrappedValue)) centimeters")
        }
    }
}

// MARK: - 3c. Ready

struct ReadyScreen: View {
    let person: String
    let plan: HaircutPlan
    @Binding var path: [Route]
    @Environment(CutterConnection.self) private var cutter
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 14) {
                        IconRow(systemImage: "person.crop.circle", title: person, detail: "Head scan saved")
                        Divider().overlay(Color.brand.line)
                        IconRow(systemImage: "scissors", title: plan.name, detail: plan.summary)
                    }
                    .brandCard(padding: 20)

                    CutterCard()

                    if cutter.isConnected, let s = cutter.status {
                        if s.isStopped {
                            faultCard(s)
                        }
                        setupCard(s)
                    }

                    if let error {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.subheadline)
                            .foregroundStyle(Color.brand.ink)
                            .brandCard()
                    }

                    Button("Practice without the cutter") {
                        path.append(.cutting(person: person, plan: plan, practice: true))
                    }
                    .font(.headline)
                    .foregroundStyle(Color.brand.primary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .padding(16)
            }
            VStack(spacing: 10) {
                Button(working ? "Starting…" : "Start Haircut") {
                    Task { await startCut() }
                }
                .buttonStyle(.brandPrimary)
                .disabled(!(cutter.status?.canStart ?? false) || working)
                // Homing moves the guard, so STOP is on screen whenever the cutter is connected.
                if cutter.isConnected {
                    StopButton { Task { await cutter.stop() } }
                }
            }
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Ready")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { cutter.startPolling() }
        .onDisappear { cutter.stopPolling() }
    }

    /// What the controller still needs before it can cut: homing and sensor calibration.
    @ViewBuilder
    private func setupCard(_ s: ControllerStatus) -> some View {
        let homed = s.machine?.homed ?? (s.state != "NOT_HOMED")
        let calibrated = s.calibration?.calibrated ?? false
        VStack(alignment: .leading, spacing: 14) {
            IconRow(systemImage: homed ? "checkmark.circle" : "circle",
                    title: "Guard homed",
                    detail: homed ? "Zeroed on the Hall sensor" : "The guard finds its zero on the Hall sensor.") {
                if !homed {
                    Button("Home") { run { try await cutter.home() } }
                        .font(.headline).foregroundStyle(Color.brand.primary).buttonStyle(.plain)
                        .disabled(s.busy ?? false)
                }
            }
            Divider().overlay(Color.brand.line)
            IconRow(systemImage: calibrated ? "checkmark.circle" : "circle",
                    title: "Sensors calibrated",
                    detail: calibrated ? "The cutter knows where it is on the head"
                                       : "Calibrate in the PC's operator page, or use the standard calibration.") {
                if homed && !calibrated && s.state == "IDLE" {
                    Button("Standard") { run { try await cutter.useDefaultCalibration() } }
                        .font(.headline).foregroundStyle(Color.brand.primary).buttonStyle(.plain)
                }
            }
        }
        .brandCard(padding: 20)
    }

    /// Shown when the cutter stopped itself (a fault) or STOP was pressed.
    private func faultCard(_ s: ControllerStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("The cutter stopped", systemImage: "exclamationmark.octagon")
                .font(.headline)
                .foregroundStyle(Color.brand.stop)
            Text(s.fault.map { "Reason: \($0)" } ?? s.message)
                .font(.subheadline)
                .foregroundStyle(Color.brand.ink)
            Text("Fix the cause first (for a Hall fault: check the sensor's wires and that the magnet passes 1–3 mm from it), then clear the fault and home again.")
                .font(.subheadline)
                .foregroundStyle(Color.brand.muted)
            Button("Clear fault") { run { try await cutter.reset() } }
                .font(.headline)
                .foregroundStyle(Color.brand.primary)
                .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .brandCard(padding: 20)
    }

    private func run(_ action: @escaping () async throws -> Void) {
        Task {
            error = nil
            do { try await action() } catch { self.error = error.localizedDescription }
        }
    }

    private func startCut() async {
        working = true
        error = nil
        do {
            try await cutter.start(plan)
            path.append(.cutting(person: person, plan: plan, practice: false))
        } catch {
            self.error = error.localizedDescription
        }
        working = false
    }
}

// MARK: - 3d. Cutting

struct CuttingScreen: View {
    let person: String
    let plan: HaircutPlan
    /// Practice: no cutter, the phone moves a pretend cutter over the head.
    let practice: Bool
    @Binding var path: [Route]
    @Environment(HeadStore.self) private var heads
    @Environment(CutterConnection.self) private var cutter
    @State private var mesh: HeadMesh?
    @State private var sim = PracticeCutter()
    @State private var error: String?

    private var spot: (yaw: Double, pitch: Double)? {
        if practice { return (sim.yaw, sim.pitch) }
        guard let l = cutter.status?.location else { return nil }
        return (l.yaw, l.pitch)
    }
    private var guardNow: Double? { practice ? sim.guardMM : cutter.status?.machine?.guard }
    private var needHere: Double? {
        if practice { return sim.target }
        return cutter.status?.live?.need_guard
    }
    private var regionText: String {
        if practice { return GuardMap.regionName(yaw: sim.yaw, pitch: sim.pitch) }
        guard let r = cutter.status?.location?.region else { return "—" }
        return r == "nape" ? "neck" : r
    }
    private var message: String {
        if practice { return sim.done ? "Practice done." : "Practice: the guard follows the style as a pretend cutter moves." }
        if let e = error { return e }
        return cutter.status?.live?.hint ?? cutter.status?.message ?? "Connecting…"
    }
    private var finished: Bool { practice ? sim.done : cutter.status?.state == "DONE" }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HeadPreviewCard(mesh: mesh, plan: plan, cutterSpot: spot, height: 280)
                    readout
                    Text(message)
                        .font(.body)
                        .foregroundStyle(Color.brand.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .brandCard()
                }
                .padding(16)
            }
            bottomButtons
        }
        .brandBackground()
        .navigationTitle(practice ? "Practice" : plan.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(!practice && !finished)
        .task { mesh = await loadHeadMesh(person, from: heads) }
        .onAppear {
            if practice { sim.start(plan) } else { cutter.startPolling() }
        }
        .onDisappear {
            if practice { sim.stop() } else { cutter.stopPolling() }
        }
    }

    private var readout: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Guard now").font(.subheadline).foregroundStyle(Color.brand.muted)
                Text(guardNow.map { "\(GuardRange.cm($0)) cm" } ?? "—")
                    .font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.brand.ink)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("Style here").font(.subheadline).foregroundStyle(Color.brand.muted)
                Text(needHere.map { "\(GuardRange.cm($0)) cm" } ?? "—")
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.brand.ink)
                Text(regionText.capitalized)
                    .font(.subheadline)
                    .foregroundStyle(Color.brand.muted)
            }
        }
        .brandCard(padding: 18)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var bottomButtons: some View {
        VStack(spacing: 10) {
            if practice {
                Button(sim.done ? "Practice Again" : "Restart Practice") { sim.start(plan) }
                    .buttonStyle(.brandSecondary)
                Button("Done") { path.removeLast() }
                    .buttonStyle(.brandPrimary)
            } else if finished {
                Button("Back to Home") { path.removeAll() }
                    .buttonStyle(.brandPrimary)
            } else {
                Button("Finish Haircut") {
                    Task {
                        do { try await cutter.finish() } catch { self.error = error.localizedDescription }
                    }
                }
                .buttonStyle(.brandSecondary)
                StopButton { Task { await cutter.stop() } }
            }
        }
        .padding(16)
        .background(Color.brand.bg)
    }
}

// MARK: - Practice

/// A pretend cutter for trying a style without hardware: it moves over the head in bands,
/// and the guard follows the style's length at the real drive's speed (about 5 mm/s).
@Observable
final class PracticeCutter {
    private(set) var yaw = 0.0
    private(set) var pitch = 20.0
    private(set) var guardMM = GuardRange.max
    private(set) var target = GuardRange.max
    private(set) var done = false

    private var task: Task<Void, Never>?
    private static let guardSpeed = 5.0      // mm/s, like the M4 lead-screw drive
    private static let moveSpeed = 22.0      // degrees of yaw per second

    func start(_ plan: HaircutPlan) {
        stop()
        done = false
        guardMM = GuardRange.max
        // bands from the crown down; each band sweeps around the head and back
        let bands: [Double] = [15, 35, 50, 62, 72, 82, 92, 100]
        task = Task { [weak self] in
            let dt = 0.05
            for (n, p) in bands.enumerated() {
                let sweep: [Double] = n.isMultiple(of: 2) ? [-175, 175] : [175, -175]
                var y = sweep[0]
                let step = (sweep[1] > sweep[0] ? 1.0 : -1.0) * Self.moveSpeed * dt
                while (step > 0 ? y <= sweep[1] : y >= sweep[1]) {
                    guard let self, !Task.isCancelled else { return }
                    if GuardMap.inCutZone(yaw: y, pitch: p) {
                        self.yaw = y
                        self.pitch = p
                        self.target = GuardMap.length(yaw: y, pitch: p, plan: plan)
                        let diff = self.target - self.guardMM
                        self.guardMM += max(-Self.guardSpeed * dt, min(Self.guardSpeed * dt, diff))
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    y += step * (GuardMap.inCutZone(yaw: y, pitch: p) ? 1 : 4)
                }
            }
            self?.done = true
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

// MARK: - STOP

/// The STOP button (style guide): full width, stop color, bold STOP, always reachable while anything can move.
struct StopButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("STOP")
                .font(.title3.weight(.heavy))
                .frame(maxWidth: .infinity, minHeight: BrandMetrics.stopButtonMinHeight)
                .foregroundStyle(Color.brand.onStop)
                .background(Color.brand.stop, in: RoundedRectangle(cornerRadius: BrandMetrics.buttonRadius))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Stops the blade and the guard right away.")
    }
}
