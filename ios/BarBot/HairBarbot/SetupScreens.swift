//
//  SetupScreens.swift
//  HairBarbot
//
//  Two steps from the Ready checklist:
//    - Line up: the phone matches the person's face to their scanned head, so it knows where the
//      whole head is while it can only see the face (same as BarBot's Track tab Line Up).
//    - Cutter setup: how the cutter's motion sensor sits inside it (once per cutter). Hold the
//      cutter still in a few different positions with its tags toward the camera, then twist it.
//      The math is in the CutterFusion package (MountCalibrator), the steps in CutterIMUCalibration.
//

import SwiftUI

// MARK: - Line up

struct LineUpScreen: View {
    let person: String
    @Environment(HeadStore.self) private var heads
    @Environment(CutterTracker.self) private var tracker
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .intro
    @State private var progress = 0.0
    @State private var sounds = ScanSounds()

    enum Phase: Equatable {
        case intro, countdown(Int), collecting, computing, done(String), failed(String)
    }

    private var head: SavedHead? { heads.heads.first { $0.name == person } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: icon)
                        .font(.system(size: 64))
                        .foregroundStyle(Color.brand.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.title2.bold())
                        .foregroundStyle(Color.brand.ink)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                    Text(message)
                        .font(.body)
                        .foregroundStyle(Color.brand.muted)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                    if phase == .collecting {
                        ProgressView(value: progress)
                            .tint(Color.brand.primary)
                    }
                    if phase == .intro || phase == .collecting {
                        Label(tracker.faceTracked ? "The phone sees your face" : "The phone can't see your face yet",
                              systemImage: tracker.faceTracked ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline)
                            .foregroundStyle(tracker.faceTracked ? Color.brand.ink : Color.brand.muted)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
            }
            Group {
                switch phase {
                case .intro, .failed:
                    Button(phase == .intro ? "Line Up" : "Try Again", action: run)
                        .buttonStyle(.brandPrimary)
                        .disabled(!tracker.faceTracked || head == nil)
                case .done:
                    Button("Done") { dismiss() }
                        .buttonStyle(.brandPrimary)
                default:
                    EmptyView()
                }
            }
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Line up")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            tracker.setHead(head)
            tracker.start()
        }
        .onDisappear {
            tracker.lineUpCollector = nil
            tracker.stop()
            sounds.stop()
        }
    }

    private var icon: String {
        switch phase {
        case .done: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        default: "face.smiling"
        }
    }

    private var title: String {
        switch phase {
        case .intro: "Look at the phone"
        case .countdown(let n): "\(n)"
        case .collecting: "Hold still…"
        case .computing: "Lining up…"
        case .done: "Lined up"
        case .failed: "Try again"
        }
    }

    private var message: String {
        switch phase {
        case .intro: "Sit as you will for the haircut, with the phone on its stand. Look straight at it with a relaxed face, then tap Line Up and keep still for a moment."
        case .countdown, .collecting: "Keep looking at the phone with a relaxed face."
        case .computing: "Matching your face to \(person)'s scan."
        case .done(let text), .failed(let text): text
        }
    }

    /// Countdown, about a second of face frames, then snap them onto the scanned head
    /// (same steps as BarBot's Track tab).
    private func run() {
        guard let head else { return }
        sounds.start()
        Task {
            for n in stride(from: 3, through: 1, by: -1) {
                phase = .countdown(n)
                sounds.say("\(n)")
                try? await Task.sleep(for: .seconds(1))
            }
            let collector = LineUpCollector()
            progress = 0
            tracker.lineUpCollector = collector
            phase = .collecting
            var waited = 0
            while !collector.isDone && waited < 300 {
                try? await Task.sleep(for: .milliseconds(20))
                progress = collector.progress
                waited += 1
                if tracker.lineUpCollector !== collector { return }   // screen was left
            }
            tracker.lineUpCollector = nil
            guard collector.isDone else {
                fail("Your face wasn't seen long enough. Face the phone and try again.")
                return
            }
            if let problem = collector.problem {
                fail(problem)
                return
            }
            phase = .computing
            let points = collector.averagedPoints
            let moved = (collector.movedMillimeters, collector.movedDegrees, collector.expression)
            do {
                let lineUp = try await Task.detached(priority: .userInitiated) {
                    try LineUpMaker.make(points: points, head: head, movedMillimeters: moved.0,
                                         movedDegrees: moved.1, expression: moved.2)
                }.value
                guard lineUp.usedPoints >= 100 else {
                    fail("Your face didn't match \(person)'s scan. Is this the right person?")
                    return
                }
                var updated = head
                updated.lineUp = lineUp
                try heads.update(updated)
                tracker.setHead(updated)
                phase = .done(String(format: "The phone knows where your head is (matched to about %.0f mm).",
                                     max(1, lineUp.rmsError * 1000)))
                sounds.playDone()
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private func fail(_ text: String) {
        phase = .failed(text)
        sounds.play(.warning)
    }
}

// MARK: - Cutter setup (motion sensor)

struct CutterSetupScreen: View {
    @Environment(CutterTracker.self) private var tracker
    @Environment(CutterLink.self) private var link
    @Environment(\.dismiss) private var dismiss
    @State private var started = false
    @State private var result: String?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Set up the motion sensor")
                            .font(.title3.bold())
                            .foregroundStyle(Color.brand.ink)
                        Text("The cutter has a motion sensor inside. This teaches the phone how it sits, so the phone can follow the cutter even behind your head. You only do it once for each cutter.")
                            .font(.body)
                            .foregroundStyle(Color.brand.muted)
                    }
                    .brandCard(padding: 20)

                    VStack(alignment: .leading, spacing: 14) {
                        IconRow(systemImage: "1.circle", title: "Hold it still, then turn it",
                                detail: "Hold the cutter in front of the phone with a black-and-white tag toward the camera. Keep it still for a moment, then turn it to a new position and hold again. About 8 times.")
                        IconRow(systemImage: "2.circle", title: "Twist it",
                                detail: "Then twist it quickly back and forth for 5 seconds, tags toward the camera.")
                    }
                    .brandCard(padding: 20)

                    Label(tracker.tagsSeen ? "The camera sees the cutter's tags" : "The camera can't see a tag",
                          systemImage: tracker.tagsSeen ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                        .foregroundStyle(tracker.tagsSeen ? Color.brand.ink : Color.brand.muted)

                    if started, let text = tracker.calibrationText {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(text)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.brand.ink)
                            if let hint = tracker.calibrationHint {
                                Text(hint)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.brand.muted)
                            }
                        }
                        .brandCard()
                    }
                    if let result {
                        Label(result, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
                            .font(.body)
                            .foregroundStyle(Color.brand.ink)
                            .brandCard()
                    }
                }
                .padding(16)
            }
            VStack(spacing: 10) {
                if !started || failed {
                    Button(failed ? "Try Again" : "Start") {
                        failed = false
                        result = nil
                        started = true
                        tracker.startIMUCalibration()
                    }
                    .buttonStyle(.brandPrimary)
                    .disabled(link.phase != .connected)
                } else if tracker.calibrationFinished {
                    Button("Save") { save() }
                        .buttonStyle(.brandPrimary)
                } else if tracker.calibrationCanSkip {
                    Button("Skip the twist") { tracker.skipCalibrationTwist() }
                        .buttonStyle(.brandSecondary)
                }
            }
            .padding(16)
        }
        .brandBackground()
        .navigationTitle("Cutter setup")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            tracker.link = link
            tracker.start()
        }
        .onDisappear {
            tracker.cancelIMUCalibration()
            tracker.stop()
        }
    }

    private func save() {
        guard let mount = tracker.takeCalibrationResult() else {
            failed = true
            result = "That didn't work. Try again, turning the cutter further between positions."
            return
        }
        do {
            try tracker.saveMount(mount)
            result = "The motion sensor is set up."
            dismiss()
        } catch {
            failed = true
            result = error.localizedDescription
        }
    }
}
