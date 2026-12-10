//
//  CutterTracker.swift
//  HairBarbot
//
//  Where the head and the cutter are, for a haircut. The same tracking as BarBot's Cutter Track
//  tab (it uses the same shared parts in Shared/Tracking and the CutterFusion package), without
//  the 3D scene, the test recorder or the engineering readouts:
//
//    - head: Apple's face pose × the person's line-up × the depth "Fix", One Euro smoothing;
//    - cutter: AprilTags in the front camera's picture + the cutter's IMU (Bluetooth, ~100/s) in
//      CutterFusionFilter, with the three force pads as contact updates. Without an IMU
//      calibration it falls back to the tags alone;
//    - each frame: the guard's centre point and the cutter's into-scalp axis in HEAD space, with
//      their uncertainty, for HeadSpotLocator (HaircutControl).
//
//  It also collects face frames for a line-up, and runs the IMU calibration (Cutter setup).
//  One ARSession for all of it, started by the screen that needs it.
//

import ARKit
import CutterFusion
import Foundation
import HaircutControl
import simd

/// One frame of tracking, as the haircut loop needs it.
struct TrackSample {
    var time: TimeInterval
    var faceTracked: Bool
    /// Guard point and into-scalp axis in head space, pads pressed.
    var input: LocatorInput
    /// A tag pose arrived recently.
    var tagsFresh: Bool
}

@Observable
final class CutterTracker: NSObject, ARSessionDelegate {
    static let maxTagRate = 30.0           // pictures per second sent for tag detection
    static let fusedWithin = 0.15          // a tag this recent counts as "tags seen"
    static let tagsOnlyFresh = 0.3         // tags only (no IMU): a pose this recent is used
    static let contactInterval = 0.05      // contact updates to the filter, at most this often (s)

    // Tag and pad settings: the defaults BarBot's Cutter Track tab settled on.
    var tagSizeMm = 40.0
    var rotations: [Int: Int] = [0: 0, 1: 0, 2: 2]   // back tag mounted upside down
    var swapSides = true
    var decimate: Float = 2
    var forceThreshold = 400

    // MARK: What screens read (changes only when the value changes)

    let isSupported = ARFaceTrackingConfiguration.isSupported
    private(set) var isRunning = false
    private(set) var faceTracked = false
    private(set) var padsPressed: [Bool] = [false, false, false]
    /// A tag pose arrived in the last half second.
    private(set) var tagsSeen = false
    private(set) var failure: String?
    /// The IMU mount calibration in use (saved in Documents/Cutter/imu-mount.json).
    private(set) var mount: MountCalibration = .uncalibrated
    /// Why the fused cutter pose isn't available (nil = it is).
    private(set) var fusionProblem: String?

    // IMU calibration (Cutter setup)
    private(set) var calibrationText: String?
    private(set) var calibrationHint: String?
    private(set) var calibrationFinished = false
    private(set) var calibrationCanSkip = false

    /// Called every frame (~60 a second) with the tracking for the haircut loop.
    @ObservationIgnored var onFrame: ((TrackSample) -> Void)?
    /// While set, every tracked face frame is added (for a line-up).
    @ObservationIgnored var lineUpCollector: LineUpCollector?
    /// The Bluetooth link: IMU samples, force pads, guard length.
    @ObservationIgnored weak var link: CutterLink? {
        didSet { if isRunning { attachIMU() } }
    }

    // MARK: Inside

    @ObservationIgnored private let arSession = ARSession()
    @ObservationIgnored private let tagTracker = CutterTagTracker()
    @ObservationIgnored private var headFilter = OneEuroPoseFilter()
    @ObservationIgnored private let fusion = CutterFusionFilter(mount: .uncalibrated)
    @ObservationIgnored private let homeGuardInBody = FusionConfig().guardInBody
    @ObservationIgnored private var boardClock = BoardClock()
    @ObservationIgnored private var calibration: CutterIMUCalibration?
    @ObservationIgnored private var headToFace: simd_float4x4?
    @ObservationIgnored private var headName: String?
    @ObservationIgnored private var depthChecker: DepthChecker?
    @ObservationIgnored private var headDistance: HeadDistance?
    @ObservationIgnored private var fixCorrection: simd_float4x4?
    @ObservationIgnored private var fixUpdated = Date.distantPast
    @ObservationIgnored private var headWorld: simd_float4x4?
    @ObservationIgnored private var lastCameraToWorld = matrix_identity_float4x4
    @ObservationIgnored private var lastTagSubmit: TimeInterval = 0
    @ObservationIgnored private var lastFrameTime: TimeInterval = 0
    @ObservationIgnored private var forceContact = ForceContact()
    @ObservationIgnored private var lastContactTime = -Double.infinity
    @ObservationIgnored private var lastIMUForceTime = -Double.infinity
    /// Tags only: the newest tag pose in the real camera frame.
    @ObservationIgnored private var lastTagPose: (rotation: Mat3, origin: Vec3, time: TimeInterval)?
    /// Pads as the haircut sees them: held while the guard motor runs (the pads read motor shake
    /// then, so ForceContact drops them; the cutter hasn't left the head because the guard moved).
    @ObservationIgnored private var seatedPads: [Bool] = [false, false, false]

    nonisolated private static let expressionKeys: [ARFaceAnchor.BlendShapeLocation] = [
        .jawOpen, .mouthSmileLeft, .mouthSmileRight, .mouthFunnel, .mouthPucker,
        .browInnerUp, .browOuterUpLeft, .browOuterUpRight, .browDownLeft, .browDownRight,
        .cheekPuff, .noseSneerLeft, .noseSneerRight,
    ]

    override init() {
        super.init()
        arSession.delegate = self
        if let saved = Self.loadMount() { setMount(saved) }
    }

    func start() {
        guard isSupported else {
            failure = "This iPhone has no front 3D camera (TrueDepth)."
            return
        }
        guard !isRunning else { return }
        let configuration = ARFaceTrackingConfiguration()
        configuration.worldAlignment = .camera      // poses relative to the phone
        configuration.isLightEstimationEnabled = false
        arSession.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        isRunning = true
        failure = nil
        fusion.reset()
        headFilter.reset()
        attachIMU()
    }

    func stop() {
        guard isRunning else { return }
        arSession.pause()
        isRunning = false
        link?.onIMU = nil
        calibration = nil
        calibrationText = nil
        lineUpCollector = nil
        faceTracked = false
    }

    /// The person to track (their saved head and line-up). Nil = none.
    func setHead(_ head: SavedHead?) {
        headToFace = head?.lineUp?.headToFaceMatrix
        guard head?.name != headName || head?.lineUp == nil else { return }
        headName = head?.name
        headFilter.reset()
        headWorld = nil
        fixCorrection = nil
        depthChecker = nil
        headDistance = nil
        guard let head else { return }
        let shape = head.shapeData
        depthChecker = try? DepthChecker(shape: shape)
        let name = head.name
        Task {
            let distance = try? await Task.detached(priority: .userInitiated) { try HeadDistance(shape: shape) }.value
            if self.headName == name { self.headDistance = distance }
        }
    }

    // MARK: IMU mount calibration (saved per phone, for the cutter it was made with)

    private static var mountURL: URL { URL.documentsDirectory.appending(path: "Cutter/imu-mount.json") }

    static func loadMount() -> MountCalibration? {
        guard let data = try? Data(contentsOf: mountURL) else { return nil }
        return try? JSONDecoder().decode(MountCalibration.self, from: data)
    }

    func setMount(_ m: MountCalibration) {
        guard m != fusion.mount else { return }
        fusion.mount = m
        fusion.reset()
        boardClock.latency = m.latency
        mount = m
    }

    func saveMount(_ m: MountCalibration) throws {
        try FileManager.default.createDirectory(at: Self.mountURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(m).write(to: Self.mountURL, options: .atomic)
        setMount(m)
    }

    func startIMUCalibration() {
        calibration = CutterIMUCalibration(latency: boardClock.latency)
        calibrationFinished = false
        updateCalibrationText()
    }

    func cancelIMUCalibration() {
        calibration = nil
        calibrationText = nil
        calibrationHint = nil
        calibrationFinished = false
    }

    func skipCalibrationTwist() {
        calibration?.skipTwist()
        updateCalibrationText()
    }

    /// The finished calibration (nil if not finished, or it failed). Ends the calibration.
    func takeCalibrationResult() -> MountCalibration? {
        defer { cancelIMUCalibration() }
        guard case .finished = calibration?.phase else { return nil }
        return calibration?.result
    }

    private func updateCalibrationText() {
        guard let calibration else { return }
        let text = calibration.instruction
        if calibrationText != text { calibrationText = text }
        if calibrationHint != calibration.hint { calibrationHint = calibration.hint }
        let skip = calibration.phase == .twist
        if calibrationCanSkip != skip { calibrationCanSkip = skip }
        if case .finished = calibration.phase, !calibrationFinished { calibrationFinished = true }
    }

    // MARK: Frames

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let face = frame.anchors.compactMap { $0 as? ARFaceAnchor }.first
        let tracked = face?.isTracked == true
        let faceWorld = face?.transform
        let faceVertices = face?.geometry.vertices ?? []
        let blendShapes = face?.blendShapes ?? [:]
        let expression = Self.expressionKeys.map { blendShapes[$0]?.floatValue ?? 0 }.max() ?? 0
        let time = frame.timestamp
        let picture = frame.capturedImage
        let intrinsics = frame.camera.intrinsics
        let cameraToWorld = frame.camera.transform
        let depth = frame.capturedDepthData
        let imageSize = frame.camera.imageResolution
        let maskWorld: [SIMD3<Float>] = face.map { f in
            faceVertices.map { v in
                let w = f.transform * SIMD4(v, 1)
                return SIMD3(w.x, w.y, w.z)
            }
        } ?? []
        MainActor.assumeIsolated {
            lastFrameTime = time
            lastCameraToWorld = cameraToWorld

            // Head
            if tracked, let faceWorld {
                if !faceTracked { faceTracked = true }
                if let collector = lineUpCollector, !collector.isDone {
                    collector.add(vertices: faceVertices, pose: faceWorld, expression: expression)
                }
                updateHead(face: faceWorld, time: time)
                if let depth, let checker = depthChecker, let headToFace {
                    let input = DepthCheckInput(depth: depth, intrinsics: intrinsics, imageSize: imageSize,
                                                cameraToWorld: cameraToWorld,
                                                worldToHead: (faceWorld * headToFace).inverse,
                                                maskWorld: maskWorld, correct: true)
                    checker.submit(input) { result in
                        Task { @MainActor in self.applyFix(result) }
                    }
                }
            } else {
                if faceTracked { faceTracked = false }
                headWorld = nil
                headFilter.reset()
            }

            // Cutter: a picture for tag detection (skipped by the tracker while busy). With the IMU
            // running, its predicted orientation is the tag solver's prior.
            if time - lastTagSubmit >= 1 / Self.maxTagRate {
                lastTagSubmit = time
                if fusionReady(now: time), let e = fusion.estimate(at: time), e.sigmaRotationDeg < 5 {
                    tagTracker.setPrior(e.rotation)
                }
                let input = CutterTagInput(picture: picture, intrinsics: intrinsics, cameraToWorld: cameraToWorld,
                                           time: time, tagSize: tagSizeMm / 1000, rotations: rotations,
                                           swapSides: swapSides, decimate: decimate)
                tagTracker.submit(input) { result in
                    Task { @MainActor in self.applyTags(result) }
                }
            }

            updateForceFromEX()
            updateGuardLength()
            updateFusionProblem(now: time)
            updateCalibrationText()
            let seen = lastTagPose.map { time - $0.time < 0.5 } ?? false
            if tagsSeen != seen { tagsSeen = seen }
            onFrame?(sample(time: time, cameraToWorld: cameraToWorld))
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated { failure = message }
    }

    /// Apple's face pose, the line-up, the depth Fix, then smoothing.
    private func updateHead(face: simd_float4x4, time: TimeInterval) {
        guard let headToFace else {
            headWorld = nil
            return
        }
        let pose = face * headToFace * (fixCorrection ?? matrix_identity_float4x4)
        headWorld = headFilter.update(pose, time: time)
    }

    private func applyFix(_ result: DepthCheckFrame) {
        if let c = result.correction {
            fixCorrection = c.inverse   // applied to the head, not the points
            fixUpdated = Date()
        } else if Date().timeIntervalSince(fixUpdated) > 1 {
            fixCorrection = nil
        }
    }

    /// The cutter in head space, for the locator.
    private func sample(time: TimeInterval, cameraToWorld: simd_float4x4) -> TrackSample {
        var input = LocatorInput(padsPressed: seatedPads.filter { $0 }.count)
        let tagsFresh = lastTagPose.map { time - $0.time <= Self.fusedWithin } ?? false
        guard faceTracked, let head = headWorld else {
            return TrackSample(time: time, faceTracked: false, input: input, tagsFresh: tagsFresh)
        }
        // The cutter in the real camera frame C: fused (tags + IMU), else the latest tag pose.
        var pose: (rotation: Mat3, origin: Vec3, sigmaPosition: Double?, sigmaRotationDeg: Double)?
        if fusionReady(now: time), let e = fusion.estimate(at: time) {
            pose = (e.rotation, e.origin, e.sigmaPosition, e.sigmaRotationDeg)
        } else if let t = lastTagPose, time - t.time <= Self.tagsOnlyFresh {
            pose = (t.rotation, t.origin, 0.003, 2)
        }
        if let pose {
            let worldToHead = head.inverse
            func toHead(_ bodyPoint: Vec3) -> SIMD3<Double> {
                let cam = Frames.arkitPoint(fromReal: pose.origin + pose.rotation * bodyPoint)
                let w = cameraToWorld * SIMD4(Float(cam.x), Float(cam.y), Float(cam.z), 1)
                let h = worldToHead * w
                return SIMD3(Double(h.x), Double(h.y), Double(h.z))
            }
            let offset = CutterGeometry.guardOffset(lengthMm: link?.status?.guardMm)
            let guardBody = homeGuardInBody + Vec3(Double(offset.x), Double(offset.y), Double(offset.z))
            let inward = Vec3(CutterGeometry.guardDirection) * 0.05
            let g = toHead(guardBody)
            let axis = toHead(guardBody + inward) - g
            input.guardPoint = g
            input.positionSigma = pose.sigmaPosition
            input.intoScalp = simd_length(axis) > 1e-6 ? simd_normalize(axis) : nil
            input.rotationSigmaDeg = pose.sigmaRotationDeg
        }
        return TrackSample(time: time, faceTracked: true, input: input, tagsFresh: tagsFresh)
    }

    // MARK: IMU

    private func attachIMU() {
        link?.onIMU = { [weak self] line in self?.addIMU(line) }
    }

    private func addIMU(_ line: CutterIMULine) {
        guard isRunning else { return }
        let mapped = boardClock.map(boardMicros: line.boardMicros, arrival: line.arrival)
        let sample = IMUSample(time: mapped.time, rawQ: line.q, rawAcc: line.acceleration, rawLinear: line.linear,
                               rawGyro: line.gyro, calibration: line.calibration)
        if fusion.mount.isCalibrated { fusion.addIMU(sample) }
        calibration?.addIMU(sample, unshiftedTime: mapped.unshifted)
        if let force = line.force { handleForce(force, time: mapped.time, fromIMU: true) }
    }

    private func fusionReady(now: TimeInterval) -> Bool {
        fusion.mount.isCalibrated && link?.phase == .connected && fusion.imuAlive(at: now) && fusion.isRunning
    }

    private func updateFusionProblem(now: TimeInterval) {
        let problem: String? = {
            guard fusion.mount.isCalibrated else { return "The cutter's motion sensor isn't set up yet." }
            guard link?.phase == .connected else { return "The cutter isn't connected." }
            guard fusion.imuAlive(at: now) else { return "No motion data from the cutter." }
            guard fusion.isRunning else { return "Show the cutter's tags to the camera once." }
            return nil
        }()
        if fusionProblem != problem { fusionProblem = problem }
    }

    // MARK: Tags

    private func applyTags(_ frame: CutterTagFrame) {
        guard isRunning else { return }
        if let rotation = frame.cameraRotation, let origin = frame.cameraOrigin {
            lastTagPose = (rotation, origin, frame.time)
            let measurement = TagMeasurement(time: frame.time, rotation: rotation, origin: origin,
                                             tagsUsed: frame.tags.filter(\.used).count, rmsPx: frame.rmsPx,
                                             ambiguous: frame.ambiguous)
            if fusion.mount.isCalibrated { fusion.addTag(measurement) }
            calibration?.addTag(rotation: rotation, time: frame.time, clean: frame.rmsPx < 1.5 && !frame.ambiguous)
        } else if let t = lastTagPose, frame.time - t.time > 3 {
            tagTracker.resetPrior()
        }
    }

    // MARK: Force pads

    private var motorRunning: Bool {
        (link?.extra?.motorPower ?? 0) != 0 || link?.status?.state == 1
    }

    /// Pads from the EX line (10 a second), only when the IM lines don't carry them (older firmware).
    private func updateForceFromEX() {
        forceContact.threshold = forceThreshold
        guard let force = link?.extra?.force, force.count == 3, link?.phase == .connected else {
            if padsPressed.contains(true) || seatedPads.contains(true) {
                forceContact.reset()
                seatedPads = [false, false, false]
                padsPressed = [false, false, false]
            }
            return
        }
        if lastFrameTime - lastIMUForceTime > 0.3 {
            handleForce(force, time: lastFrameTime, fromIMU: false)
        }
    }

    private func handleForce(_ force: [Int], time: TimeInterval, fromIMU: Bool) {
        if fromIMU { lastIMUForceTime = time }
        let running = motorRunning
        let pressed = forceContact.update(force: force, time: time, motorRunning: running)
        if !running { seatedPads = pressed }
        if padsPressed != seatedPads { padsPressed = seatedPads }
        if fromIMU, forceContact.anyPressed, time - lastContactTime >= Self.contactInterval {
            addContact(pressed: pressed, time: time)
        }
    }

    /// Each pressed pad → the head surface under it → a contact update for the filter
    /// (same as BarBot's Cutter Track session).
    private func addContact(pressed: [Bool], time: TimeInterval) {
        guard fusionReady(now: time), let head = headWorld, let headDistance,
              let e = fusion.estimate(at: time) else { return }
        let offset = CutterGeometry.guardOffset(lengthMm: link?.status?.guardMm)
        let cameraToHead = head.inverse * lastCameraToWorld
        let headToCamera = cameraToHead.inverse
        let pads = CutterGeometry.forcePads.filter { $0.index < pressed.count && pressed[$0.index] }
        let bodyPoints = pads.map { Vec3($0.point + offset) }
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
        fusion.addContact(ContactMeasurement(time: time, pads: contactPads))
        lastContactTime = time
    }

    /// The guard length the cutter reports moves the point whose uncertainty the filter reports.
    private func updateGuardLength() {
        let offset = CutterGeometry.guardOffset(lengthMm: link?.phase == .connected ? link?.status?.guardMm : nil)
        fusion.config.guardInBody = homeGuardInBody + Vec3(Double(offset.x), Double(offset.y), Double(offset.z))
    }
}
