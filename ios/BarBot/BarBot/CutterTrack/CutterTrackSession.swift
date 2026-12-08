//
//  CutterTrackSession.swift
//  BarBot
//
//  Runs face tracking with no camera view, and every frame:
//    - places the lined-up head exactly as the Track tab does (Apple's face pose + line-up,
//      depth "Fix", One Euro smoothing),
//    - sends the camera picture to CutterTagTracker (up to 30 per second) for the cutter pose,
//    - fades the cutter after 0.5 s without a tag pose and hides it after 3 s.
//  No IMU yet: when the tags are out of view, the cutter stays where it was last seen.
//

import ARKit
import Foundation
import simd

/// Settings the session reads each frame (from the tab's stored settings).
struct CutterTrackSettings {
    var tagSizeMm = 40.0
    var rotations: [Int: Int] = [0: 0, 1: 0, 2: 0]
    var swapSides = true
    var decimate: Float = 2
    var forceThreshold = 400
}

final class CutterTrackSession: NSObject, ARSessionDelegate {
    static let maxTagRate = 30.0          // pictures per second sent for tag detection
    static let staleAfter = 0.5           // seconds without a tag pose: draw faded
    static let hideAfter = 3.0            // seconds without a tag pose: hide

    let state: CutterTrackState
    let scene = CutterScene()
    let arSession = ARSession()
    var settings = CutterTrackSettings()
    /// The Bluetooth link, for the force sensors (optional).
    weak var cutterLink: CutterLink?

    private let tagTracker = CutterTagTracker()
    private var headFilter = OneEuroPoseFilter()
    private var cutterFilter = OneEuroPoseFilter()
    private var headToFace: simd_float4x4?
    private var headKey: String?
    private var depthChecker: DepthChecker?
    private var headDistance: HeadDistance?
    private var lastTagSubmit: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0
    private var running = false

    init(state: CutterTrackState) {
        self.state = state
        super.init()
        arSession.delegate = self
    }

    func start() {
        guard ARFaceTrackingConfiguration.isSupported else {
            state.faceStatus = .unsupported
            return
        }
        let configuration = ARFaceTrackingConfiguration()
        configuration.worldAlignment = .camera   // poses relative to the phone, like the Track tab
        configuration.isLightEstimationEnabled = false
        arSession.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        running = true
    }

    func stop() {
        arSession.pause()
        running = false
        state.recorder = nil
    }

    /// The lined-up head to track and draw (nil = none).
    func setHead(mesh: HeadMesh?, key: String?, headToFace: simd_float4x4?, shape: Data?) {
        self.headToFace = headToFace
        let wanted = (mesh == nil || headToFace == nil) ? nil : key
        guard wanted != headKey else { return }
        headKey = wanted
        headFilter.reset()
        state.headWorld = nil
        state.fixCorrection = nil
        depthChecker = nil
        headDistance = nil
        scene.setHead(wanted == nil ? nil : mesh)
        guard wanted != nil, let shape else { return }
        depthChecker = try? DepthChecker(shape: shape)
        let key = wanted
        Task {
            let distance = try? await Task.detached(priority: .userInitiated) { try HeadDistance(shape: shape) }.value
            if self.headKey == key { self.headDistance = distance }
        }
    }

    // MARK: Frames

    // Called on the main thread (the session's default delegate queue).
    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let face = frame.anchors.compactMap { $0 as? ARFaceAnchor }.first
        let tracked = face?.isTracked == true
        let faceWorld = face?.transform
        let time = frame.timestamp
        let picture = frame.capturedImage
        let intrinsics = frame.camera.intrinsics
        let cameraToWorld = frame.camera.transform
        let phoneWorld = frame.camera.viewMatrix(for: .portrait).inverse
        let depth = frame.capturedDepthData
        let imageSize = frame.camera.imageResolution
        let maskWorld: [SIMD3<Float>] = face.map { f in
            f.geometry.vertices.map { v in
                let w = f.transform * SIMD4(v, 1)
                return SIMD3(w.x, w.y, w.z)
            }
        } ?? []
        MainActor.assumeIsolated {
            lastFrameTime = time
            countFrame()
            scene.setPhone(phoneWorld)

            // Head
            if tracked, let faceWorld {
                state.faceStatus = .tracking
                updateHead(face: faceWorld, time: time)
                if state.fixOn, let depth, let checker = depthChecker, let headToFace {
                    let input = DepthCheckInput(depth: depth, intrinsics: intrinsics, imageSize: imageSize,
                                                cameraToWorld: cameraToWorld,
                                                worldToHead: (faceWorld * headToFace).inverse,
                                                maskWorld: maskWorld, correct: true)
                    checker.submit(input) { result in
                        Task { @MainActor in self.applyFix(result) }
                    }
                }
            } else {
                if state.faceStatus != .unsupported { state.faceStatus = .noFace }
                state.headWorld = nil
                headFilter.reset()
            }

            // Cutter: send a picture for tag detection (the tracker skips it if still busy)
            if time - lastTagSubmit >= 1 / Self.maxTagRate {
                lastTagSubmit = time
                let input = CutterTagInput(picture: picture, intrinsics: intrinsics, cameraToWorld: cameraToWorld,
                                           time: time, tagSize: settings.tagSizeMm / 1000,
                                           rotations: settings.rotations, swapSides: settings.swapSides,
                                           decimate: settings.decimate)
                tagTracker.submit(input) { result in
                    Task { @MainActor in self.applyTags(result) }
                }
            }

            updateSource(now: time)
            updateForce()
            updateGuardDistance()
            scene.update(head: state.headWorld, cutter: state.cutterWorld, source: state.source,
                         seen: Set(state.tagsUsed))
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated { state.faceStatus = .failed(message) }
    }

    private func countFrame() {
        state.arCount += 1
        let elapsed = Date().timeIntervalSince(state.arCountStart)
        if elapsed >= 1 {
            state.arFramesPerSecond = Double(state.arCount) / elapsed
            state.arCount = 0
            state.arCountStart = Date()
            state.thermal = ProcessInfo.processInfo.thermalState
        }
    }

    /// Apple's face pose, the line-up, the depth Fix, then smoothing (same as the Track tab).
    private func updateHead(face: simd_float4x4, time: TimeInterval) {
        guard let headToFace else {
            state.headWorld = nil
            return
        }
        let apple = face * headToFace
        let pose = state.fixOn ? apple * (state.fixCorrection ?? matrix_identity_float4x4) : apple
        let smoothed = headFilter.update(pose, time: time)
        state.headWorld = state.smoothOn ? smoothed : pose
    }

    private func applyFix(_ result: DepthCheckFrame) {
        guard state.fixOn else {
            state.fixCorrection = nil
            return
        }
        state.fixRms = result.snapRms
        if let c = result.correction {
            state.fixCorrection = c.inverse   // applied to the head, not the points
            state.fixUpdated = Date()
        } else if Date().timeIntervalSince(state.fixUpdated) > 1 {
            state.fixCorrection = nil
        }
    }

    private func applyTags(_ frame: CutterTagFrame) {
        guard running else { return }
        state.tagsSeen = frame.tags.map(\.id).sorted()
        state.tagsUsed = frame.tags.filter(\.used).map(\.id).sorted()
        state.detectMs = frame.detectMs
        state.solveMs = frame.solveMs
        state.imageSize = frame.imageSize
        state.detectCount += 1
        if let world = frame.cutterWorld {
            state.poseCount += 1
            state.rmsPx = frame.rmsPx
            state.ambiguous = frame.ambiguous
            state.agreeMm = frame.agreeMm
            state.agreeDeg = frame.agreeDeg
            // After a long gap, start the smoothing over (so it doesn't slide in from the old pose)
            if frame.time - state.lastFixTime > Self.hideAfter { cutterFilter.reset() }
            let smoothed = cutterFilter.update(world, time: frame.time)
            state.cutterWorld = state.smoothOn ? smoothed : world
            state.lastFixTime = frame.time
        } else if frame.time - state.lastFixTime > Self.hideAfter {
            tagTracker.resetPrior()
        }
        let elapsed = Date().timeIntervalSince(state.detectCountStart)
        if elapsed >= 1 {
            state.detectionsPerSecond = Double(state.detectCount) / elapsed
            state.posesPerSecond = Double(state.poseCount) / elapsed
            state.detectCount = 0
            state.poseCount = 0
            state.detectCountStart = Date()
        }
        record(frame)
    }

    private func updateSource(now: TimeInterval) {
        let age = now - state.lastFixTime
        state.source = age <= Self.staleAfter ? .tags : age <= Self.hideAfter ? .stale : .lost
        if state.source == .lost { state.cutterWorld = nil }
    }

    private func updateForce() {
        guard let force = cutterLink?.extra?.force, !force.isEmpty, cutterLink?.connectedName != nil else {
            state.forceMax = nil
            state.contact = false
            return
        }
        let top = force.max() ?? 0
        state.forceMax = top
        state.contact = top >= settings.forceThreshold
    }

    /// Smallest distance from the guard's contact points to the head's surface.
    private func updateGuardDistance() {
        guard let head = state.headWorld, let cutter = state.cutterWorld, let headDistance else {
            state.guardDistance = nil
            return
        }
        let cutterToHead = head.inverse * cutter
        // cutterWorld places the cutter mirrored left to right (see CutterTagTracker)
        let points = CutterGeometry.guardPoints.map { p in
            let h = cutterToHead * SIMD4(-p.x, p.y, p.z, 1)
            return SIMD3(h.x, h.y, h.z)
        }
        state.guardDistance = headDistance.distances(points).compactMap { $0 }.min()
    }

    // MARK: Test recording

    func startRecording(label: String) {
        state.recorder = CutterRecorder(label: label)
        state.recordProgress = 0
    }

    /// Saves the next picture sent for tag detection (TrackLogs/tag-picture-*.pgm).
    func saveTagPicture() {
        tagTracker.saveNextPicture { message in
            Task { @MainActor in self.onRecordingFinished?(message) }
        }
    }

    /// Called with the summary text when a recording finishes.
    var onRecordingFinished: ((String) -> Void)?

    private func record(_ frame: CutterTagFrame) {
        guard let recorder = state.recorder else { return }
        let inHead: simd_float4x4? = {
            guard let head = state.headWorld, let cutter = frame.cutterWorld else { return nil }
            return head.inverse * cutter
        }()
        let row = CutterRecorder.Row(time: frame.time, tags: frame.tags.count,
                                     used: frame.tags.filter(\.used).count, ok: frame.cutterWorld != nil,
                                     rmsPx: frame.rmsPx, agreeMm: frame.agreeMm, agreeDeg: frame.agreeDeg,
                                     detectMs: frame.detectMs, cutter: frame.cutterWorld, cutterInHead: inHead,
                                     guardMm: state.guardDistance.map { $0 * 1000 },
                                     force: state.forceMax, contact: state.contact)
        state.recordProgress = recorder.add(row)
        if state.recordProgress >= 1 {
            let summary = recorder.finish()
            state.recorder = nil
            onRecordingFinished?(summary)
        }
    }
}
