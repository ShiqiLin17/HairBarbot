//
//  CutterTrackView.swift
//  BarBot
//
//  The Cutter Track tab: the lined-up head (tracked as in the Track tab) and the cutter
//  (from its AprilTags), drawn in 3D with no camera picture, to check that the cutter
//  tracks to the head. Plan: "Claude outputs/cutter-tracking-plan.md".
//
//  Use: line up a head in the Track tab first. Put the phone on its stand facing you, hold
//  the cutter so the front camera sees at least one tag, and orbit the view (drag) to look
//  from the side: from the phone's own view, a cutter that is too far away looks right.
//

import ARKit
import SceneKit
import simd
import SwiftUI

struct CutterTrackView: View {
    @Environment(HeadStore.self) private var heads
    @Environment(CutterLink.self) private var cutterLink
    /// The same head the Track tab uses (and its line-up).
    @AppStorage("trackHeadName") private var headName = ""
    @AppStorage("cutterTagSizeMm") private var tagSizeMm = 40.0
    @AppStorage("cutterTagRotation0") private var rotation0 = 0
    @AppStorage("cutterTagRotation1") private var rotation1 = 0
    @AppStorage("cutterTagRotation2") private var rotation2 = 2   // back tag is mounted upside down
    @AppStorage("cutterSwapSideTags") private var swapSides = true   // ID 0 on the right plate, ID 1 on the left
    @AppStorage("cutterTagDecimate") private var decimate = 2.0
    @AppStorage("cutterForceThreshold") private var forceThreshold = 400
    @AppStorage("cutterPanelFolded") private var panelFolded = false

    @State private var state = CutterTrackState()
    @State private var session: CutterTrackSession?
    @State private var mesh: HeadMesh?
    @State private var showSettings = false
    @State private var summary: String?
    /// The Phone view is selected (drawn as ARKit gives it, like a selfie). The tab opens in Side.
    @State private var selfieView = false

    private var head: SavedHead? { heads.heads.first { $0.name == headName } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if state.faceStatus == .unsupported {
                Text("This phone doesn't support face tracking.")
                    .foregroundStyle(.white)
                    .padding()
            } else if let session {
                // ARKit's front-camera world is a mirror image of the real one (x = your right,
                // your face at -z: a left-handed frame), so drawn as is it looks like a selfie.
                // Phone keeps that, to match the Track tab: turn your head right and it turns
                // right on screen. Side, Top and orbiting are flipped back so they show the real
                // world (a right turn seen from the side or above looks right). Touches flip
                // with the view, so dragging to orbit still feels normal.
                CutterSceneView(scene: session.scene)
                    .scaleEffect(x: selfieView ? 1 : -1, y: 1)
                    .ignoresSafeArea()
            }
            VStack {
                readout
                    .padding(.horizontal)
                Spacer()
                controls
                    .padding(.horizontal)
                    .padding(.bottom, 12)
            }
        }
        .onAppear {
            if head == nil { headName = heads.heads.first?.name ?? "" }
            let s = CutterTrackSession(state: state)
            s.cutterLink = cutterLink
            s.onRecordingFinished = { text in summary = text }
            session = s
            applySettings()
            applyHead()
            s.start()
        }
        .onDisappear {
            session?.stop()
            session = nil
            state.faceStatus = .starting
        }
        .task(id: headName) {
            mesh = nil
            applyHead()
            guard let head else { return }
            mesh = try? await Task.detached(priority: .userInitiated) { try HeadMesh.build(head) }.value
            applyHead()
        }
        .onChange(of: head?.lineUp?.created) { applyHead() }
        .onChange(of: settingsKey) { applySettings() }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .alert("Test Finished", isPresented: Binding(get: { summary != nil }, set: { if !$0 { summary = nil } })) {
            Button("OK") { summary = nil }
        } message: {
            Text(summary ?? "")
        }
    }

    // MARK: Session plumbing

    private var rotations: [Int: Int] { [0: rotation0, 1: rotation1, 2: rotation2] }

    private var settingsKey: String { "\(tagSizeMm)|\(rotation0)|\(rotation1)|\(rotation2)|\(swapSides)|\(decimate)|\(forceThreshold)" }

    private func applySettings() {
        guard let session else { return }
        session.settings = CutterTrackSettings(tagSizeMm: tagSizeMm, rotations: rotations, swapSides: swapSides,
                                               decimate: Float(decimate), forceThreshold: forceThreshold)
        session.scene.setTagRotations(rotations, swapSides: swapSides)
    }

    private func applyHead() {
        session?.setHead(mesh: head?.lineUp == nil ? nil : mesh,
                         key: head.map { "\($0.name)|\($0.lineUp?.created.timeIntervalSince1970 ?? 0)|\(mesh != nil)" },
                         headToFace: head?.lineUp?.headToFaceMatrix,
                         shape: head?.shapeData)
    }

    // MARK: Pieces

    private var readout: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                withAnimation(.snappy) { panelFolded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Circle().fill(sourceColor).frame(width: 9, height: 9)
                    Text("Cutter \(state.source.rawValue)").bold()
                    Text(tagsText).lineLimit(1)
                    Spacer()
                    if let d = state.guardDistance {
                        Text(String(format: "guard %+.1f mm", d * 1000)).bold()
                    }
                    Image(systemName: panelFolded ? "chevron.down" : "chevron.up")
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .tint(.primary)

            if !panelFolded {
                Text(headText)
                Text(String(format: "tags: %.0f pictures/s, %.0f poses/s · detect %.1f ms · solve %.1f ms · %d×%d",
                            state.detectionsPerSecond, state.posesPerSecond, state.detectMs, state.solveMs,
                            state.imageSize.x, state.imageSize.y))
                Text(poseText)
                Text(guardText)
                Text(String(format: "AR %.0f/s · thermal %@ · tag %.1f mm · rot %d/%d/%d · decimate %.1g",
                            state.arFramesPerSecond, thermalText, tagSizeMm,
                            rotation0 * 90, rotation1 * 90, rotation2 * 90, decimate))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption.monospacedDigit())
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var controls: some View {
        VStack(spacing: 8) {
            if state.recorder != nil {
                ProgressView(value: state.recordProgress) { Text("Recording 10 s…").font(.caption) }
                    .tint(.white)
                    .padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
            HStack(spacing: 8) {
                viewButton("Phone", .phone)
                viewButton("Side", .side)
                viewButton("Top", .top)
                if selfieView {
                    Text("selfie").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Fix", isOn: $state.fixOn).toggleStyle(.button)
                Toggle("Smooth", isOn: $state.smoothOn).toggleStyle(.button)
            }
            HStack(spacing: 8) {
                Menu {
                    Button("Steadiness (cutter still)") { record("still") }
                    Button("Touch test (guard on scalp)") { record("touch") }
                    Button("Two tags in view") { record("two-tags") }
                    Button("Dropout (cover the tags)") { record("dropout") }
                } label: {
                    Label("Record 10 s", systemImage: "record.circle")
                }
                .buttonStyle(.bordered)
                .disabled(state.recorder != nil)
                Button {
                    session?.saveTagPicture()
                } label: {
                    Label("Picture", systemImage: "camera")
                }
                .buttonStyle(.bordered)
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                }
                .buttonStyle(.bordered)
            }
        }
        .font(.callout)
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func viewButton(_ title: String, _ preset: CutterScene.ViewPreset) -> some View {
        Button(title) {
            session?.scene.show(preset, head: state.headWorld, cutter: state.cutterWorld)
            selfieView = preset == .phone
        }
        .buttonStyle(.bordered)
    }

    private func record(_ label: String) {
        session?.startRecording(label: label)
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $tagSizeMm, in: 20...60, step: 0.5) {
                        Text(String(format: "Black square: %.1f mm", tagSizeMm))
                    }
                } header: {
                    Text("Tag size")
                } footer: {
                    Text("The edge of the black square, measured on the mounted tag. Every distance scales with this number.")
                }
                Section {
                    Toggle("Swap left and right tags", isOn: $swapSides)
                } header: {
                    Text("Which tag is where")
                } footer: {
                    Text(swapSides
                         ? "On: ID 0 is on the right plate, ID 1 on the left. Turn off if the cutter shows up turned around (guard pointing away from your head)."
                         : "Off: ID 0 is on the left plate, ID 1 on the right (the CAD notes). Turn on if the cutter shows up turned around (guard pointing away from your head).")
                }
                Section {
                    rotationPicker(swapSides ? "ID 0 (right)" : "ID 0 (left)", $rotation0)
                    rotationPicker(swapSides ? "ID 1 (left)" : "ID 1 (right)", $rotation1)
                    rotationPicker("ID 2 (back)", $rotation2)
                } header: {
                    Text("Tag turns in their pockets")
                } footer: {
                    Text("As mounted: ID 0 0°, ID 1 0°, ID 2 (back) 180°. 0° = the tag reads upright with the electronics side up. The white bar on each drawn tag marks its printed top. With two tags in view, \"tags agree\" should be a few mm and a few degrees.")
                }
                Section {
                    Picker("Detection size", selection: $decimate) {
                        Text("Full (slower, sees farther)").tag(1.0)
                        Text("1/1.5").tag(1.5)
                        Text("Half (default)").tag(2.0)
                        Text("1/3 (fastest)").tag(3.0)
                    }
                } header: {
                    Text("Speed")
                }
                Section {
                    Stepper(value: $forceThreshold, in: 50...4000, step: 50) {
                        Text("Touching above \(forceThreshold) (raw)")
                    }
                    Text(cutterLink.connectedName == nil ? "Cutter not connected (Cutter tab)."
                         : "Force sensors now: \(state.forceMax.map(String.init) ?? "–")")
                        .foregroundStyle(.secondary)
                } header: {
                    Text("Force sensors")
                }
                Section {
                    Picker("Head", selection: $headName) {
                        ForEach(heads.heads) { h in
                            Text(h.lineUp == nil ? "\(h.name) (no line-up)" : h.name).tag(h.name)
                        }
                    }
                } header: {
                    Text("Head")
                } footer: {
                    Text("Line up the head in the Track tab. This tab uses the same head and line-up.")
                }
            }
            .navigationTitle("Cutter Track")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func rotationPicker(_ title: String, _ value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(0..<4) { Text("\($0 * 90)°").tag($0) }
        }
    }

    // MARK: Text

    private var sourceColor: Color {
        switch state.source {
        case .tags: .green
        case .stale: .yellow
        case .lost: .gray
        }
    }

    private var tagsText: String {
        state.tagsSeen.isEmpty ? "· no tags" : "· tags " + state.tagsSeen.map(String.init).joined(separator: ",")
    }

    private var headText: String {
        guard let head else { return "head: none saved (Scan tab)" }
        guard head.lineUp != nil else { return "head: \(head.name) has no line-up (Track tab)" }
        switch state.faceStatus {
        case .starting: return "head: starting…"
        case .unsupported: return "head: face tracking not supported"
        case .noFace: return "head: no face in view"
        case .failed(let message): return "head: \(message)"
        case .tracking:
            let fix = !state.fixOn ? "fix off"
                : state.fixCorrection == nil ? "fix waiting" : String(format: "fix %.1f mm", state.fixRms * 1000)
            return "head: \(head.name) tracked · \(fix)"
        }
    }

    private var poseText: String {
        guard state.source != .lost else { return "pose: none" }
        var text = String(format: "pose: %.2f px", state.rmsPx)
        if state.ambiguous { text += " · one tag, ambiguous (picked closest to last)" }
        if let mm = state.agreeMm, let deg = state.agreeDeg {
            text += String(format: " · tags agree %.1f mm / %.1f°", mm, deg)
        }
        if let c = state.cutterWorld, let h = state.headWorld {
            let d = simd_distance(SIMD3(c.columns.3.x, c.columns.3.y, c.columns.3.z),
                                  SIMD3(h.columns.3.x, h.columns.3.y, h.columns.3.z))
            text += String(format: " · %.0f mm from head", d * 1000)
        }
        return text
    }

    private var guardText: String {
        let distance = state.guardDistance.map { String(format: "guard to scalp %+.1f mm", $0 * 1000) }
            ?? "guard to scalp: –"
        guard let force = state.forceMax else { return distance + " · force sensors: not connected" }
        return distance + " · force \(force)" + (state.contact ? " TOUCHING" : "")
    }

    private var thermalText: String {
        switch state.thermal {
        case .nominal: "ok"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "?"
        }
    }
}

/// Shows the scene with orbit (drag) and zoom (pinch).
struct CutterSceneView: UIViewRepresentable {
    let scene: CutterScene

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = scene.scene
        view.pointOfView = scene.cameraNode
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.antialiasingMode = .multisampling4X
        view.rendersContinuously = true
        view.preferredFramesPerSecond = 60
        scene.view = view
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {}
}
