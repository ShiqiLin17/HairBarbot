//
//  CutterTrackSession.swift
//  BarBot
//
//  Runs face tracking with no camera view, and every frame:
//    - places the lined-up head exactly as the Track tab does (Apple's face pose + line-up,
//      depth "Fix", One Euro smoothing),
//    - sends the camera picture to CutterTagTracker (up to 30 per second) for the cutter pose,
//    - places the cutter.
//
//  The cutter, two ways:
//    - IMU fusion (default, once "Calibrate IMU" is done and the cutter is connected): the tag poses
//      and the cutter's IMU samples (Bluetooth, ~100/s) go into CutterFusionFilter (the CutterFusion
//      package). Tags seen: TAGS+IMU. Tags lost: the IMU carries the pose on (IMU), drawn fading as
//      the filter's uncertainty grows, and hidden past a limit.
//    - Tags only (fusion off, not calibrated, or no IMU): as before, One Euro smoothing; held at the
//      last pose and faded after 0.5 s without tags, hidden after 3 s.
//
//  Force pads: each IM line carries the three pads (ForceContact turns them into pressed or not).
//  With fusion running and a head, each pressed pad becomes a contact for the filter (at most
//  20 a second): the head surface under the pad, as a plane in the camera frame. The filter pulls
//  that pad onto the plane (CutterFusionFilter's contact update).
//

import ARKit
import CutterFusion
import Foundation
import simd

/// Settings the session reads each frame (from the tab's stored settings).
struct CutterTrackSettings {
    var tagSizeMm = 40.0
    var rotations: [Int: Int] = [0: 0, 1: 0, 2: 0]
    var swapSides = true
    var decimate: Float = 2
    var forceThreshold = 400
    /// Feed pressed force pads into the fusion (off: still logged, for comparison).
    var useContact = true
    /// IMU fusion: hide the cutter when the guard's uncertainty passes this (mm), or after this long
    /// without tags (s).
    var hideSigmaMm = 25.0
    var maxCoast = 3.0
}

final class CutterTrackSession: NSObject, ARSessionDelegate {
    static let maxTagRate = 30.0          // pictures per second sent for tag detection
    static let staleAfter = 0.5           // tags only: seconds without a tag pose before drawing faded
    static let hideAfter = 3.0            // tags only: seconds without a tag pose before hiding
    static let fusedWithin = 0.15         // fusion: a tag this recent counts as "tags seen"
    /// Contacts sent to the filter at most this often (s). Its noise (contactSigma) is per update,
    /// and head-model error doesn't average out over time, so more updates would over-trust it.
    static let contactInterval = 0.05

    let state: CutterTrackState
    let scene = CutterScene()
    let arSession = ARSession()
    var settings = CutterTrackSettings()
    /// The Bluetooth link: force sensors and IMU samples (optional).
    weak var cutterLink: CutterLink? {
        didSet { if running { attachIMU() } }
    }

    private let tagTracker = CutterTagTracker()
    private var headFilter = OneEuroPoseFilter()
    private var cutterFilter = OneEuroPoseFilter()
    private let fusion = CutterFusionFilter(mount: .uncalibrated)
    /// The guard's middle with the guard at home (the filter reports the uncertainty there).
    private let homeGuardInBody = FusionConfig().guardInBody
    private var boardClock = BoardClock()
    private var calibration: CutterIMUCalibration?
    private var tagsOnlyWorld: simd_float4x4?
    private var lastCameraToWorld = matrix_identity_float4x4
    private var lastReacquireTime = -Double.infinity
    private var imuCount = 0
    private var imuCountStart = Date()
    private var headToFace: simd_float4x4?
    private var headKey: String?
    private var depthChecker: DepthChecker?
    private var headDistance: HeadDistance?
    private var lastTagSubmit: TimeInterval = 0
    private var lastFrameTime: TimeInterval = 0
    private var running = false
    private var forceContact = ForceContact()
    private var lastContactTime = -Double.infinity
    /// Phone time of the newest IM line that carried the force pads (older firmware: EX only).
    private var lastIMUForceTime = -Double.infinity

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
        attachIMU()
    }

    func stop() {
        arSession.pause()
        running = false
        cutterLink?.onIMU = nil
        state.recorder = nil
        calibration = nil
        state.calibrationText = nil
    }

    /// The IMU mount calibration to use (from the tab's stored settings).
    func setMount(_ mount: MountCalibration) {
        guard mount != fusion.mount else { return }
        fusion.mount = mount
        fusion.reset()
        boardClock.latency = mount.latency
        state.mount = mount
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
            lastCameraToWorld = cameraToWorld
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

            // Cutter: send a picture for tag detection (the tracker skips it if still busy). With
            // the IMU running, its predicted orientation becomes the tag solver's prior.
            if time - lastTagSubmit >= 1 / Self.maxTagRate {
                lastTagSubmit = time
                if fusionBlockReason(now: time) == nil, let e = fusion.estimate(at: time), e.sigmaRotationDeg < 5 {
                    tagTracker.setPrior(e.rotation)
                }
                let input = CutterTagInput(picture: picture, intrinsics: intrinsics, cameraToWorld: cameraToWorld,
                                           time: time, tagSize: settings.tagSizeMm / 1000,
                                           rotations: settings.rotations, swapSides: settings.swapSides,
                                           decimate: settings.decimate)
                tagTracker.submit(input) { result in
                    Task { @MainActor in self.applyTags(result) }
                }
            }

            updateCutter(now: time, cameraToWorld: cameraToWorld)
            updateForce()
            updateGuardLength()
            updateGuardDistance()
            updateCalibrationText()
            let rawFresh = time - state.rawTagTime < 0.15
            scene.update(head: state.headWorld, cutter: state.cutterWorld, source: state.source,
                         seen: Set(state.tagsUsed), sigma: state.sigmaPosition,
                         hideSigma: settings.hideSigmaMm / 1000, raw: rawFresh ? state.rawTagWorld : nil,
                         time: time)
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

    // MARK: IMU

    private func attachIMU() {
        cutterLink?.onIMU = { [weak self] line in self?.addIMU(line) }
    }

    private func addIMU(_ line: CutterIMULine) {
        guard running else { return }
        let mapped = boardClock.map(boardMicros: line.boardMicros, arrival: line.arrival)
        let sample = IMUSample(time: mapped.time, rawQ: line.q, rawAcc: line.acceleration, rawLinear: line.linear,
                               rawGyro: line.gyro, calibration: line.calibration)
        if fusion.mount.isCalibrated { fusion.addIMU(sample) }
        calibration?.addIMU(sample, unshiftedTime: mapped.unshifted)
        if let force = line.force { handleForce(force, time: mapped.time, fromIMU: true) }
        state.recorder?.addIMU(CutterRecorder.IMURow(line: line, time: mapped.time,
                                                     pressed: line.force == nil ? nil : forceContact.pressed))
        // HUD numbers, once a second (not 100 times)
        imuCount += 1
        let elapsed = Date().timeIntervalSince(imuCountStart)
        if elapsed >= 1 {
            state.imuPerSecond = Double(imuCount) / elapsed
            state.imuDropped = boardClock.dropped
            state.imuCalibration = line.calibration
            state.imuClockOffsetMs = boardClock.offset.map { $0 * 1000 }
            state.rejectedTags = fusion.rejectedTags
            state.fusionRestarts = fusion.restarts
            imuCount = 0
            imuCountStart = Date()
        }
    }

    /// Why the fused pose can't be shown right now (nil = it can).
    private func fusionBlockReason(now: TimeInterval) -> String? {
        guard state.fusionOn else { return "off" }
        guard fusion.mount.isCalibrated else { return "IMU not calibrated (Settings → Calibrate IMU)" }
        guard cutterLink?.connectedName != nil else { return "cutter not connected (Cutter tab)" }
        guard fusion.imuAlive(at: now) else { return "no IMU samples from the cutter" }
        guard fusion.isRunning else { return "waiting for a first tag pose" }
        return nil
    }

    /// Chooses the cutter pose to show: fused, or tags only.
    private func updateCutter(now: TimeInterval, cameraToWorld: simd_float4x4) {
        if let reason = fusionBlockReason(now: now) {
            state.fusionBlocked = reason == "off" ? nil : reason
            state.sigmaPosition = nil
            state.sigmaRotationDeg = nil
            state.sinceTag = nil
            let age = now - state.lastFixTime
            state.source = age <= Self.staleAfter ? .tags : age <= Self.hideAfter ? .stale : .lost
            state.cutterWorld = state.source == .lost ? nil : tagsOnlyWorld
            return
        }
        state.fusionBlocked = nil
        guard let e = fusion.estimate(at: now) else {
            state.source = .lost
            state.cutterWorld = nil
            return
        }
        state.sigmaPosition = e.sigmaPosition
        state.sigmaRotationDeg = e.sigmaRotationDeg
        state.sinceTag = e.sinceTag
        if e.sinceTag <= Self.fusedWithin {
            state.source = .fused
        } else if e.sigmaPosition * 1000 <= settings.hideSigmaMm && e.sinceTag <= settings.maxCoast {
            state.source = .imu
        } else {
            state.source = .lost
        }
        state.cutterWorld = state.source == .lost ? nil
            : cameraToWorld * Frames.arkitCutterToCamera(rotation: e.rotation, origin: e.origin)
    }

    // MARK: Tags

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
            state.rawTagWorld = world
            state.rawTagTime = frame.time
            // Tags only: after a long gap, start the smoothing over (so it doesn't slide in from the old pose)
            if frame.time - state.lastFixTime > Self.hideAfter { cutterFilter.reset() }
            let smoothed = cutterFilter.update(world, time: frame.time)
            tagsOnlyWorld = state.smoothOn ? smoothed : world
            state.lastFixTime = frame.time
        } else if frame.time - state.lastFixTime > Self.hideAfter {
            tagTracker.resetPrior()
        }
        if let rotation = frame.cameraRotation, let origin = frame.cameraOrigin {
            let measurement = TagMeasurement(time: frame.time, rotation: rotation, origin: origin,
                                             tagsUsed: frame.tags.filter(\.used).count, rmsPx: frame.rmsPx,
                                             ambiguous: frame.ambiguous)
            if fusion.mount.isCalibrated { fusion.addTag(measurement) }
            calibration?.addTag(rotation: rotation, time: frame.time, clean: frame.rmsPx < 1.5 && !frame.ambiguous)
        }
        if let r = fusion.lastReacquire, r.time != lastReacquireTime {
            lastReacquireTime = r.time
            state.reacquire = r
            state.recorder?.addReacquire(r)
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

    /// Force pads from the EX line (10 a second), only when the IM lines don't carry them (older
    /// firmware). Also passes the settings on.
    private func updateForce() {
        forceContact.threshold = settings.forceThreshold
        fusion.config.useContact = settings.useContact
        guard let force = cutterLink?.extra?.force, force.count == 3, cutterLink?.connectedName != nil else {
            if state.forceMax != nil {
                state.forceMax = nil
                state.forceRaw = nil
                forceContact.reset()
                setPressed([false, false, false])
            }
            return
        }
        if lastFrameTime - lastIMUForceTime > 0.3 {
            handleForce(force, time: lastFrameTime, fromIMU: false)
        }
    }

    private var motorRunning: Bool {
        (cutterLink?.extra?.motorPower ?? 0) != 0 || cutterLink?.status?.state == 1
    }

    /// One reading of the three pads. From an IM line (timestamped): may become a contact update.
    private func handleForce(_ force: [Int], time: TimeInterval, fromIMU: Bool) {
        if fromIMU { lastIMUForceTime = time }
        let pressed = forceContact.update(force: force, time: time, motorRunning: motorRunning)
        setPressed(pressed)
        let top = force.max() ?? 0
        if state.forceMax != top { state.forceMax = top }
        if state.forceRaw != force { state.forceRaw = force }
        if fromIMU, forceContact.anyPressed, time - lastContactTime >= Self.contactInterval {
            addContact(pressed: pressed, time: time)
        }
    }

    private func setPressed(_ pressed: [Bool]) {
        guard state.padsPressed != pressed else { return }
        state.padsPressed = pressed
        state.contact = pressed.contains(true)
        scene.setPressedPads(pressed)
    }

    /// Each pressed pad → the head surface under it (nearest point and outward normal), turned into
    /// the real camera frame C, → the filter. Head pose taken as known (the newest one).
    private func addContact(pressed: [Bool], time: TimeInterval) {
        guard fusionBlockReason(now: time) == nil, let head = state.headWorld, let headDistance,
              let e = fusion.estimate(at: time) else { return }
        let offset = CutterGeometry.guardOffset(lengthMm: state.guardLengthMm)
        let cameraToHead = head.inverse * lastCameraToWorld
        let headToCamera = cameraToHead.inverse
        let pads = CutterGeometry.forcePads.filter { $0.index < pressed.count && pressed[$0.index] }
        let bodyPoints = pads.map { Vec3($0.point + offset) }
        // Pad in C → ARKit camera space (p ↦ −p, see Frames) → head space
        let headPoints = bodyPoints.map { b -> SIMD3<Float> in
            let cam = Frames.arkitPoint(fromReal: e.origin + e.rotation * b)
            let h = cameraToHead * SIMD4(Float(cam.x), Float(cam.y), Float(cam.z), 1)
            return SIMD3(h.x, h.y, h.z)
        }
        let planes = headDistance.planes(headPoints)
        var contactPads: [ContactPad] = []
        for (i, pad) in pads.enumerated() {
            guard let plane = planes[i] else { continue }
            let q = headToCamera * SIMD4(plane.point, 1)
            let n = headToCamera * SIMD4(plane.normal, 0)
            contactPads.append(ContactPad(id: pad.index, padInBody: bodyPoints[i],
                                          surfacePoint: Frames.realPoint(fromARKitCamera: Vec3(SIMD3(q.x, q.y, q.z))),
                                          normal: Frames.realPoint(fromARKitCamera: Vec3(SIMD3(n.x, n.y, n.z)))))
        }
        guard !contactPads.isEmpty else { return }
        let measurement = ContactMeasurement(time: time, pads: contactPads)
        fusion.addContact(measurement)
        lastContactTime = time
        if let innovation = fusion.lastContactInnovation, innovation.time == time {
            state.contactInnovation = innovation
            state.recorder?.addContact(measurement, innovation: innovation)
        }
    }

    /// The guard length the cutter reports moves the guard in the scene, its contact points (for
    /// guard-to-scalp) and the point whose uncertainty the filter reports. Not connected: at home.
    private func updateGuardLength() {
        let length: Double? = cutterLink?.phase == .connected ? cutterLink?.status?.guardMm : nil
        state.guardLengthMm = length
        scene.setGuardLength(length)
        let offset = CutterGeometry.guardOffset(lengthMm: length)
        fusion.config.guardInBody = homeGuardInBody + Vec3(Double(offset.x), Double(offset.y), Double(offset.z))
    }

    /// Smallest distance from the guard's contact points to the head's surface.
    private func updateGuardDistance() {
        guard let head = state.headWorld, let cutter = state.cutterWorld, let headDistance else {
            state.guardDistance = nil
            return
        }
        let cutterToHead = head.inverse * cutter
        // cutterWorld places the cutter mirrored left to right (see CutterFusion/Frames.swift)
        let points = CutterGeometry.guardPoints(lengthMm: state.guardLengthMm).map { p in
            let h = cutterToHead * SIMD4(-p.x, p.y, p.z, 1)
            return SIMD3(h.x, h.y, h.z)
        }
        state.guardDistance = headDistance.distances(points).compactMap { $0 }.min()
    }

    // MARK: Calibrate IMU

    func startIMUCalibration() {
        calibration = CutterIMUCalibration(latency: boardClock.latency)
        state.calibrationDone = false
        updateCalibrationText()
    }

    func cancelIMUCalibration() {
        calibration = nil
        state.calibrationText = nil
        state.calibrationHint = nil
    }

    func skipCalibrationTwist() {
        calibration?.skipTwist()
        updateCalibrationText()
    }

    /// The finished calibration (nil if it isn't finished). Ends the calibration.
    func takeCalibrationResult() -> MountCalibration? {
        defer { cancelIMUCalibration() }
        guard case .finished = calibration?.phase else { return nil }
        return calibration?.result
    }

    private func updateCalibrationText() {
        guard let calibration else { return }
        state.calibrationText = calibration.instruction
        state.calibrationHint = calibration.hint
        state.calibrationCanSkip = calibration.phase == .twist
        if case .finished = calibration.phase { state.calibrationDone = true }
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
        var fused: simd_float4x4?
        var sigmaMm: Double?
        if fusionBlockReason(now: frame.time) == nil, let e = fusion.estimate(at: frame.time) {
            fused = lastCameraToWorld * Frames.arkitCutterToCamera(rotation: e.rotation, origin: e.origin)
            sigmaMm = e.sigmaPosition * 1000
        }
        let fusedInHead = fused.flatMap { f in state.headWorld.map { $0.inverse * f } }
        let row = CutterRecorder.Row(time: frame.time, tags: frame.tags.count,
                                     used: frame.tags.filter(\.used).count, ok: frame.cutterWorld != nil,
                                     rmsPx: frame.rmsPx, agreeMm: frame.agreeMm, agreeDeg: frame.agreeDeg,
                                     detectMs: frame.detectMs, cutter: frame.cutterWorld, cutterInHead: inHead,
                                     guardMm: state.guardDistance.map { $0 * 1000 },
                                     guardLengthMm: state.guardLengthMm,
                                     force: state.forceMax, contact: state.contact,
                                     cameraRotation: frame.cameraRotation, cameraOrigin: frame.cameraOrigin,
                                     fused: fused, fusedInHead: fusedInHead, sigmaMm: sigmaMm,
                                     source: state.source.rawValue)
        state.recordProgress = recorder.add(row)
        if state.recordProgress >= 1 {
            let summary = recorder.finish()
            state.recorder = nil
            onRecordingFinished?(summary)
        }
    }
}
