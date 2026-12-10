//
//  CutterTagTracker.swift
//  BarBot / HairBarbot (shared)
//
//  Finds the cutter's AprilTags in ARKit's front camera picture and solves the cutter pose,
//  in the background. Like DepthChecker: one picture at a time, and pictures that arrive
//  while one is being worked on are skipped, so this can never slow face tracking down.
//
//  The work itself is C (ios/Vendor/AprilTag: AprilTag 3 + cutter_pose.c), tested on a
//  computer with synthetic pictures (ios/Vendor/AprilTag/Tests/run_tests.py).
//

import Accelerate
import AprilTagC
import CoreVideo
import CutterFusion
import Foundation
import os
import simd

/// What one picture needs, copied off the AR frame.
nonisolated struct CutterTagInput: @unchecked Sendable {
    /// ARKit's camera picture (YCbCr; only the brightness plane is used).
    var picture: CVPixelBuffer
    /// Lens numbers for that picture (pixels) and camera → world.
    var intrinsics: simd_float3x3
    var cameraToWorld: simd_float4x4
    var time: TimeInterval
    /// Edge of the tags' black square (meters), and each tag's quarter turns in its pocket.
    var tagSize: Double
    var rotations: [Int: Int]
    /// IDs 0 and 1 are on the opposite plates from the CAD notes (see CutterGeometry.mounts).
    var swapSides: Bool
    /// AprilTag works on a picture this many times smaller (1 = full size: slower, sees farther).
    var decimate: Float
}

/// One tag seen in the picture.
nonisolated struct SeenTag: Sendable {
    var id: Int
    var corners: [SIMD2<Float>]
    var margin: Float
    var used: Bool
}

/// The result for one picture.
nonisolated struct CutterTagFrame: Sendable {
    var time: TimeInterval
    var tags: [SeenTag]
    /// Cutter → world (meters), if a pose passed the checks.
    var cutterWorld: simd_float4x4?
    /// The same pose in the REAL camera frame (OpenCV: x right, y down, z forward), cutter → camera.
    /// This is what the IMU fusion uses (see CutterFusion/Frames.swift).
    var cameraRotation: simd_double3x3?
    var cameraOrigin: SIMD3<Double>?
    var rmsPx: Double
    /// One tag with two similar answers; the one closest to the last good pose was used.
    var ambiguous: Bool
    /// Two or more tags: how far apart their separate poses are (mm at the cutter origin, deg).
    var agreeMm: Double?
    var agreeDeg: Double?
    var detectMs: Double
    var solveMs: Double
    var imageSize: SIMD2<Int>
}

nonisolated final class CutterTagTracker: @unchecked Sendable {
    /// Ignore detections AprilTag isn't confident about.
    static let minMargin: Float = 25
    /// Reject a pose whose tag corners land farther than this from where they were seen (rms px).
    static let maxRmsPx = 2.5
    static let threads: Int32 = 2

    private let queue = DispatchQueue(label: "CutterTagTracker", qos: .userInitiated)
    private let busy = OSAllocatedUnfairLock(initialState: false)
    /// Used only on `queue`.
    private let detector: OpaquePointer?
    private var gray = [UInt8]()
    private var lastRotation: simd_float3x3?   // camera frame (OpenCV convention)

    init() {
        detector = cp_detector_create()
    }

    deinit {
        cp_detector_destroy(detector)
    }

    /// Set by `saveNextPicture`: the next picture worked on is written to TrackLogs (for debugging
    /// detection on a computer), then `done` is called with a short message.
    private let snapshotDone = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    /// Saves the next grayscale picture the detector sees (already un-mirrored) as
    /// TrackLogs/tag-picture-<time>.pgm,
    /// with its lens numbers and what AprilTag found in a .txt next to it.
    func saveNextPicture(done: @escaping @Sendable (String) -> Void) {
        snapshotDone.withLock { $0 = done }
    }

    /// Forget the last pose (e.g. after the cutter was out of view for a while).
    func resetPrior() {
        queue.async { self.lastRotation = nil }
    }

    /// Use this rotation (cutter → camera, real frame) as the prior for the next picture, e.g. the
    /// IMU fusion's prediction. It picks between the two answers a single tag seen face-on can give.
    func setPrior(_ rotation: simd_double3x3) {
        let r = simd_float3x3(columns: (SIMD3<Float>(rotation.columns.0), SIMD3<Float>(rotation.columns.1),
                                        SIMD3<Float>(rotation.columns.2)))
        queue.async { self.lastRotation = r }
    }

    /// Works on a picture in the background, unless one is still being worked on (then skips it).
    func submit(_ input: CutterTagInput, done: @escaping @Sendable (CutterTagFrame) -> Void) {
        let start = busy.withLock { isBusy -> Bool in
            if isBusy { return false }
            isBusy = true
            return true
        }
        guard start else { return }
        queue.async { [self] in
            let frame = process(input)
            busy.withLock { $0 = false }
            done(frame)
        }
    }

    private func process(_ input: CutterTagInput) -> CutterTagFrame {
        var frame = CutterTagFrame(time: input.time, tags: [], cutterWorld: nil, cameraRotation: nil, cameraOrigin: nil,
                                   rmsPx: 0, ambiguous: false, agreeMm: nil, agreeDeg: nil, detectMs: 0, solveMs: 0,
                                   imageSize: .zero)
        // Copy the brightness plane, so ARKit gets its picture back right away
        let pb = input.picture
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let planar = CVPixelBufferIsPlanar(pb)
        let width = planar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let height = planar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        let base = planar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb)
        guard let base, width > 0, height > 0 else {
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            return frame
        }
        // ARKit's front-camera picture is mirrored (checked on a device: AprilTag found every tag
        // only after flipping saved pictures, and a ceiling label read backwards). Tags can't be
        // found in a mirrored picture, so each row is copied back to front.
        if gray.count != width * height { gray = [UInt8](repeating: 0, count: width * height) }
        gray.withUnsafeMutableBytes { dst in
            var src = vImage_Buffer(data: base, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                    rowBytes: rowBytes)
            var out = vImage_Buffer(data: dst.baseAddress, height: vImagePixelCount(height),
                                    width: vImagePixelCount(width), rowBytes: width)
            _ = vImageHorizontalReflect_Planar8(&src, &out, vImage_Flags(kvImageNoFlags))
        }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        frame.imageSize = SIMD2(width, height)

        let k = input.intrinsics
        var params = cp_params()
        params.fx = Double(k.columns.0.x)
        params.fy = Double(k.columns.1.y)
        params.cx = Double(width - 1) - Double(k.columns.2.x)   // the picture was flipped left to right
        params.cy = Double(k.columns.2.y)
        params.tag_size = input.tagSize
        params.decimate = input.decimate
        params.nthreads = Self.threads
        params.min_margin = Self.minMargin
        params.max_rms_px = Self.maxRmsPx
        if let r = lastRotation {
            params.has_prior = 1
            params.prior_R = (Double(r[0, 0]), Double(r[1, 0]), Double(r[2, 0]),
                              Double(r[0, 1]), Double(r[1, 1]), Double(r[2, 1]),
                              Double(r[0, 2]), Double(r[1, 2]), Double(r[2, 2]))
        }

        let models = CutterGeometry.models(rotations: input.rotations, swapSides: input.swapSides)
        var result = cp_result()
        gray.withUnsafeBufferPointer { g in
            models.withUnsafeBufferPointer { m in
                _ = cp_process(detector, g.baseAddress, Int32(width), Int32(height), Int32(width),
                               m.baseAddress, Int32(m.count), &params, &result)
            }
        }

        frame.detectMs = result.detect_ms
        frame.solveMs = result.solve_ms
        frame.rmsPx = result.rms_px
        frame.ambiguous = result.ambiguous != 0
        if result.agree_mm >= 0 { frame.agreeMm = result.agree_mm; frame.agreeDeg = result.agree_deg }

        let usedIDs = withUnsafeBytes(of: result.used_ids) { Array($0.bindMemory(to: Int32.self)) }
            .prefix(Int(result.used)).map { Int($0) }
        let tags = withUnsafeBytes(of: result.tags) { Array($0.bindMemory(to: cp_tag.self)) }
        frame.tags = tags.prefix(Int(result.ntags)).map { t in
            let p = withUnsafeBytes(of: t.p) { Array($0.bindMemory(to: Double.self)) }
            return SeenTag(id: Int(t.id),
                           corners: (0..<4).map { SIMD2(Float(p[2 * $0]), Float(p[2 * $0 + 1])) },
                           margin: t.margin,
                           used: usedIDs.contains(Int(t.id)))
        }

        if let done = snapshotDone.withLock({ d -> (@Sendable (String) -> Void)? in defer { d = nil }; return d }) {
            done(saveSnapshot(width: width, height: height, params: params, frame: frame))
        }

        guard result.ok != 0 else { return frame }
        // C gives cutter → camera, row-major, OpenCV camera (x right, y down, z forward), for the
        // flipped picture, so this is the real (unmirrored) pose. The prior stays in this frame.
        let r = withUnsafeBytes(of: result.R) { Array($0.bindMemory(to: Double.self)) }
        let rotation = simd_double3x3(rows: [SIMD3(r[0], r[1], r[2]), SIMD3(r[3], r[4], r[5]), SIMD3(r[6], r[7], r[8])])
        let t = SIMD3(result.t.0, result.t.1, result.t.2)
        lastRotation = simd_float3x3(columns: (SIMD3<Float>(rotation.columns.0), SIMD3<Float>(rotation.columns.1),
                                               SIMD3<Float>(rotation.columns.2)))
        frame.cameraRotation = rotation
        frame.cameraOrigin = t
        // → ARKit's camera space, which matches the mirrored picture. The pose places the cutter
        // mirrored left to right, which is how it looks in ARKit's mirrored world; CutterScene draws
        // the parts through diag(−1, 1, 1) and the guard distance mirrors the guard points the
        // same way. Details (and a unit test) in CutterFusion/Frames.swift.
        frame.cutterWorld = input.cameraToWorld * Frames.arkitCutterToCamera(rotation: rotation, origin: t)
        return frame
    }

    /// Writes `gray` as a PGM plus a text file with the lens numbers and detections.
    private func saveSnapshot(width: Int, height: Int, params: cp_params, frame: CutterTagFrame) -> String {
        let folder = URL.documentsDirectory.appending(path: "TrackLogs", directoryHint: .isDirectory)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "tag-picture-" + formatter.string(from: Date())
        var data = Data("P5\n\(width) \(height)\n255\n".utf8)
        data.append(contentsOf: gray)
        var info = String(format: "size %d %d\nfx %.3f\nfy %.3f\ncx %.3f\ncy %.3f\ndecimate %.1f\ndetect_ms %.1f\n",
                          width, height, params.fx, params.fy, params.cx, params.cy, Double(params.decimate),
                          frame.detectMs)
        info += "tags \(frame.tags.count)\n"
        for t in frame.tags {
            info += String(format: "id %d margin %.1f used %d\n", t.id, Double(t.margin), t.used ? 1 : 0)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appending(path: name + ".pgm"))
            try Data(info.utf8).write(to: folder.appending(path: name + ".txt"))
            return "Saved TrackLogs/\(name).pgm (\(width)×\(height), \(frame.tags.count) tags found)."
        } catch {
            return "Couldn't save the picture: \(error.localizedDescription)"
        }
    }
}
