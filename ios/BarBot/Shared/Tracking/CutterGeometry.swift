//
//  CutterGeometry.swift
//  BarBot / HairBarbot (shared)
//
//  Where the AprilTags and the guard are on the cutter, from the CAD assembly
//  (Complete_Hairbarbot_Cutter_CAD_Assembly.step, read with OpenCascade on 2026-12-06).
//
//  Cutter frame = the CAD assembly's origin and axes, in meters:
//    -Y points from the handle toward the head (the guard is at y ≈ -83 mm),
//    +Z points to the electronics side (ESP32 tray), -Z to the vacuum hose.
//
//  Each tag sits in a 40.6 mm pocket, 0.4 mm deep, on its plate:
//    ID 0  tag_plate_left   center (-53.55, 49.0, -6.0) mm, faces -X
//    ID 1  tag_plate_right  center (+53.55, 49.0, -6.0) mm, faces +X
//    ID 2  tag_plate_rear   center (0, 81.9, 47.0) mm,      faces +Y
//
//  How a tag is turned in its pocket can't be read from the CAD (the tag isn't modeled).
//  Rotation 0 means: the tag reads upright (as printed) when the cutter is held with +Z up.
//  As mounted (checked from photos of the cutter on 2026-12-06 by running the AprilTag
//  detector on them): ID 0 left 0°, ID 1 right 0°, ID 2 back 180°. These are the defaults;
//  the Cutter Track settings can override them, and the "tags agree" readout (two tags in
//  view) shows whether they are right.
//

import AprilTagC
import simd

nonisolated enum CutterGeometry {
    nonisolated struct TagMount: Sendable {
        let id: Int
        let name: String
        /// Tag center on the pocket floor (meters, cutter frame).
        let center: SIMD3<Float>
        /// Outward normal of the plate.
        let outward: SIMD3<Float>
        /// How the tag is turned in its pocket as mounted: quarter turns counterclockwise as
        /// seen from outside, from upright with +Z up.
        let mountedQuarterTurns: Int
    }

    /// The printed tag's "up" for rotation 0 (+Z, the electronics side).
    static let up = SIMD3<Float>(0, 0, 1)

    static let tags: [TagMount] = [
        TagMount(id: 0, name: "left", center: SIMD3(-0.05355, 0.0490, -0.0060), outward: SIMD3(-1, 0, 0), mountedQuarterTurns: 0),
        TagMount(id: 1, name: "right", center: SIMD3(0.05355, 0.0490, -0.0060), outward: SIMD3(1, 0, 0), mountedQuarterTurns: 0),
        TagMount(id: 2, name: "back", center: SIMD3(0.0, 0.0819, 0.0470), outward: SIMD3(0, 1, 0), mountedQuarterTurns: 2),
    ]

    /// One force pad (FSR) on the guard's contact face.
    nonisolated struct ForcePad: Sendable {
        /// Index in the force lists the cutter sends (EX, IM): 0 = TOUCH1 (bottom left), 1 = TOUCH2 (top), 2 = TOUCH3 (bottom right).
        let index: Int
        let pin: Int
        let name: String
        /// The pad's contact point (meters, cutter frame) with the guard at `cadGuardMm`.
        let point: SIMD3<Float>
    }

    /// The three force pads, seen from the front with +Z up. Heights from the CAD's earlier two-puck
    /// layout (top plug z = +15.6 mm, bottom bar z = −17.2 mm); the bottom pads' sideways spots
    /// measured on the cutter (2026-12-08): left 15 mm, right 20 mm from center.
    /// "Left" is −X, as for the tags (assumed). Check with the HUD dots: press one pad on the head and its
    /// dot (and the matching point in the 3-D view) should light up.
    static let forcePads: [ForcePad] = [
        ForcePad(index: 0, pin: 36, name: "bottom left", point: SIMD3(-0.0150, -0.0831, -0.0172)),
        ForcePad(index: 1, pin: 39, name: "top", point: SIMD3(0.0, -0.0831, 0.0156)),
        ForcePad(index: 2, pin: 34, name: "bottom right", point: SIMD3(0.0200, -0.0831, -0.0172)),
    ]

    /// Points on the guard's contact face (meters): the three force pads (in `forcePads` order),
    /// then the two ends of the pad bar. The guard-to-scalp distance is the smallest of these.
    static let guardPoints: [SIMD3<Float>] = forcePads.map(\.point) + [
        SIMD3(-0.0350, -0.0826, -0.0010),
        SIMD3(0.0300, -0.0826, -0.0010),
    ]

    /// Guard length the CAD shows: home, 1/2" (12.7 mm), against the hard stop. The guard points
    /// above, and the "guard" object in cutter.obj, are at this length.
    static let cadGuardMm: Float = 12.7

    /// The way the guard slides out: along the lead screw and rails, toward the head (−Y).
    static let guardDirection = SIMD3<Float>(0, -1, 0)

    /// How far the guard (and its contact points) sits from where the CAD has it, for a guard
    /// length in mm. Nil (length unknown) = at home, as in the CAD.
    static func guardOffset(lengthMm: Double?) -> SIMD3<Float> {
        guard let lengthMm else { return .zero }
        return guardDirection * max(0, Float(lengthMm) - cadGuardMm) / 1000
    }

    /// The guard contact points with the guard sticking out to this length.
    static func guardPoints(lengthMm: Double?) -> [SIMD3<Float>] {
        let offset = guardOffset(lengthMm: lengthMm)
        return guardPoints.map { $0 + offset }
    }

    /// The tag's printed left (x) and printed up (y) in the cutter frame, turned by
    /// `quarterTurns` counterclockwise as seen from outside. AprilTag's pose frame for a tag
    /// is x = printed left, y = printed up, z = x × y = into the plate.
    static func axes(_ tag: TagMount, quarterTurns: Int) -> (left: SIMD3<Float>, up: SIMD3<Float>) {
        let up0 = up
        let left0 = simd_cross(up0, -tag.outward)   // x = y × z, z = -outward
        var left = left0, upv = up0
        for _ in 0..<((quarterTurns % 4 + 4) % 4) {
            // counterclockwise as seen from outside: up → left → down → right
            (left, upv) = (-upv, left)
        }
        return (left, upv)
    }

    /// The tags, with IDs 0 and 1 exchanged between the left and right plates if `swapSides`.
    /// (On the device, 2026-12-06, the cutter showed up turned around, guard away from the head
    /// on both sides: the tag seen was taken for the one on the other side. The Cutter Track
    /// setting "Swap left and right tags" turns this on; it is the default.)
    static func mounts(swapSides: Bool) -> [TagMount] {
        guard swapSides else { return tags }
        return tags.map { tag in
            switch tag.id {
            case 0: TagMount(id: 1, name: tag.name, center: tag.center, outward: tag.outward, mountedQuarterTurns: tag.mountedQuarterTurns)
            case 1: TagMount(id: 0, name: tag.name, center: tag.center, outward: tag.outward, mountedQuarterTurns: tag.mountedQuarterTurns)
            default: tag
            }
        }
    }

    /// The tags as the C pose solver wants them.
    static func models(rotations: [Int: Int], swapSides: Bool) -> [cp_tag_model] {
        mounts(swapSides: swapSides).map { tag in
            let a = axes(tag, quarterTurns: rotations[tag.id] ?? tag.mountedQuarterTurns)
            func d(_ v: SIMD3<Float>) -> (Double, Double, Double) { (Double(v.x), Double(v.y), Double(v.z)) }
            return cp_tag_model(id: Int32(tag.id), c: d(tag.center), x: d(a.left), y: d(a.up))
        }
    }
}
