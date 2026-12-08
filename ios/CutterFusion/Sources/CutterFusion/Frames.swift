//
//  Frames.swift
//  CutterFusion
//
//  Frames used by the fusion, and the one place that converts to ARKit's mirrored world.
//
//  C  camera frame, REAL (unmirrored), OpenCV convention: x right, y down, z forward (meters).
//     This is what the AprilTag solver outputs, and the frame the filter runs in. The phone is
//     assumed to be still (on a stand), so C doubles as the "world" for the IMU.
//  B  cutter body = the CAD assembly frame (meters). −Y points from the handle toward the head.
//  I  the IMU chip's own axes.
//  N  the IMU's world (gravity-aligned, arbitrary heading in IMUPLUS mode).
//
//  Cutter orientation:  R_CB = A · Q · Bm
//     Q  = the chip's orientation, I → N (see MountCalibration.conjugate for its convention)
//     A  = N → C, a filter state (tags keep updating it; this is what removes heading drift)
//     Bm = B → I, fixed: how the board sits in the cutter (MountCalibration.bodyToIMU)
//
//  ARKit's front-camera world is a MIRROR image of the real one (see CutterTagTracker). An IMU
//  rotation is a real, physical rotation, so fusing there would invert yaw. Everything here stays
//  in C; `arkitCutterToCamera` converts once, at the end, for drawing.
//

import simd

public enum Frames {
    /// Real-frame pose (cutter → camera C, OpenCV convention) → the 4×4 that CutterScene draws:
    /// cutter → ARKit camera space, placing the cutter mirrored left to right (as it appears in
    /// ARKit's mirrored world). ARKit camera point = −(R·c + t); written as (−R·M)·(M·c) − t with
    /// M = diag(−1, 1, 1) so the rotation stays proper. Multiply by `frame.camera.transform` for world.
    public static func arkitCutterToCamera(rotation r: Mat3, origin t: Vec3) -> simd_float4x4 {
        let m = Mat3(diagonal: Vec3(-1, 1, 1))
        let ar = -1 * r * m
        let f = simd_float3x3(columns: (SIMD3<Float>(ar.columns.0), SIMD3<Float>(ar.columns.1),
                                        SIMD3<Float>(ar.columns.2)))
        var out = matrix_identity_float4x4
        out.columns.0 = SIMD4(f.columns.0, 0)
        out.columns.1 = SIMD4(f.columns.1, 0)
        out.columns.2 = SIMD4(f.columns.2, 0)
        out.columns.3 = SIMD4(SIMD3<Float>(-t), 1)
        return out
    }

    /// A point in ARKit camera space → the same physical point in the real camera frame C.
    public static func realPoint(fromARKitCamera p: Vec3) -> Vec3 { -p }

    /// A point in the real camera frame C → ARKit camera space.
    public static func arkitPoint(fromReal p: Vec3) -> Vec3 { -p }

    /// A cutter-body point as ARKit draws it (mirrored left to right, see arkitCutterToCamera).
    public static func mirroredBodyPoint(_ p: Vec3) -> Vec3 { Vec3(-p.x, p.y, p.z) }
}
