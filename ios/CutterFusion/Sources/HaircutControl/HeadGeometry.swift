//
//  HeadGeometry.swift
//  HaircutControl
//
//  Spots on the head (yaw, pitch) and the scanned head's surface, in FLAME head space:
//  meters, y = up, z = out of the face, x = toward the person's LEFT.
//
//  A spot is the direction from the head's centre: yaw = atan2(x, z) (0 = face, +90 = left ear,
//  ±180 = back), pitch = angle down from straight up (0 = crown, 90 = ear level). The centre is
//  the PC's: at ear level, about 11.5 cm below the crown, halfway front to back. The style
//  preview (HairBarbot's HeadSpots) and the cut both use this one definition.
//

import Foundation
import simd

/// A spot on the head, in degrees.
public struct Spot: Hashable, Sendable, CustomStringConvertible {
    public var yaw: Double
    public var pitch: Double

    public init(yaw: Double, pitch: Double) {
        self.yaw = yaw
        self.pitch = pitch
    }

    /// Unit direction from the head's centre (head space).
    public var direction: SIMD3<Double> { HeadSphere.direction(yaw: yaw, pitch: pitch) }

    public var description: String { String(format: "(yaw %.0f°, pitch %.0f°)", yaw, pitch) }
}

public enum HeadSphere {
    public static func direction(yaw: Double, pitch: Double) -> SIMD3<Double> {
        let y = yaw * .pi / 180, p = pitch * .pi / 180
        return SIMD3(sin(p) * sin(y), cos(p), sin(p) * cos(y))
    }

    /// The spot a direction from the head's centre points at.
    public static func spot(_ d: SIMD3<Double>) -> Spot {
        let len = simd_length(d)
        let u = len > 1e-12 ? d / len : SIMD3<Double>(0, 1, 0)
        return Spot(yaw: atan2(u.x, u.z) * 180 / .pi, pitch: acos(max(-1, min(1, u.y))) * 180 / .pi)
    }

    /// Angle between two directions, degrees.
    public static func angle(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
        let la = simd_length(a), lb = simd_length(b)
        guard la > 1e-12, lb > 1e-12 else { return 180 }
        return acos(max(-1, min(1, simd_dot(a, b) / (la * lb)))) * 180 / .pi
    }

    /// Directions covering a disc of `radius` degrees around `center` (center included),
    /// in rings, for "what's the longest length anywhere under the cutter".
    public static func disc(around center: SIMD3<Double>, radius: Double) -> [SIMD3<Double>] {
        let c = simd_normalize(center)
        guard radius > 0.01 else { return [c] }
        let helper = abs(c.y) < 0.9 ? SIMD3<Double>(0, 1, 0) : SIMD3<Double>(1, 0, 0)
        let u = simd_normalize(simd_cross(c, helper))
        let v = simd_cross(c, u)
        var out = [c]
        let rings: [(fraction: Double, count: Int)] = [(0.25, 6), (0.5, 10), (0.75, 14), (1.0, 18)]
        for ring in rings {
            let r = radius * ring.fraction * .pi / 180
            for k in 0..<ring.count {
                let a = Double(k) / Double(ring.count) * 2 * .pi
                out.append(cos(r) * c + sin(r) * (cos(a) * u + sin(a) * v))
            }
        }
        return out
    }
}

/// The scanned head's surface, for finding the spot a seated cutter points at.
/// Built once per person from the fitted head mesh (FLAME vertices and triangles).
public struct HeadSurface: Sendable {
    /// The head's centre (head space, meters): the PC's convention, see the file comment.
    public let center: SIMD3<Double>
    /// Sampled surface points: their direction from the centre and their outward normal.
    let directions: [SIMD3<Double>]
    let normals: [SIMD3<Double>]
    /// Distance from the centre to the surface, averaged (meters): turns mm into degrees.
    public let meanRadius: Double

    /// The centre rule, shared with the style preview: at ear level (11.5 cm below the crown),
    /// halfway between the front and back of the head above that level.
    public static func center(vertices v: [Float]) -> SIMD3<Float> {
        let n = v.count / 3
        guard n > 0 else { return .zero }
        var maxY = -Float.greatestFiniteMagnitude
        for i in 0..<n { maxY = max(maxY, v[3 * i + 1]) }
        let cy = maxY - 0.115
        var minZ = Float.greatestFiniteMagnitude, maxZ = -Float.greatestFiniteMagnitude
        for i in 0..<n where v[3 * i + 1] > cy {
            minZ = min(minZ, v[3 * i + 2]); maxZ = max(maxZ, v[3 * i + 2])
        }
        return SIMD3(0, cy, (minZ + maxZ) / 2)
    }

    /// - Parameters:
    ///   - vertices: x, y, z per vertex (meters, head space)
    ///   - triangles: three vertex indices per triangle
    ///   - maxSamples: surface points kept for the search (every n-th vertex in the cut area)
    public init(vertices v: [Float], triangles t: [UInt32], maxSamples: Int = 5000) {
        let n = v.count / 3
        let c = HeadSurface.center(vertices: v)
        center = SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z))
        func p(_ i: Int) -> SIMD3<Double> {
            SIMD3(Double(v[3 * i]), Double(v[3 * i + 1]), Double(v[3 * i + 2]))
        }
        // Vertex normals: area-weighted sum of the triangle normals around each vertex.
        var acc = [SIMD3<Double>](repeating: .zero, count: n)
        var k = 0
        while k + 2 < t.count {
            let a = Int(t[k]), b = Int(t[k + 1]), d = Int(t[k + 2])
            k += 3
            guard a < n, b < n, d < n else { continue }
            let fn = simd_cross(p(b) - p(a), p(d) - p(a))
            acc[a] += fn; acc[b] += fn; acc[d] += fn
        }
        // Keep vertices above the ears and neck (with margin): that's where a cutter can sit.
        var candidates = [Int]()
        for i in 0..<n {
            let s = HeadSphere.spot(p(i) - center)
            if s.pitch <= GuardMap.maxPitch(yaw: s.yaw) + 20, simd_length(acc[i]) > 0 { candidates.append(i) }
        }
        let stride = max(1, candidates.count / max(1, maxSamples))
        var dirs = [SIMD3<Double>](), norms = [SIMD3<Double>]()
        var radiusSum = 0.0
        for (j, i) in candidates.enumerated() where j % stride == 0 {
            var nrm = simd_normalize(acc[i])
            let d = p(i) - center
            if simd_dot(nrm, d) < 0 { nrm = -nrm }          // outward, whatever the triangle winding
            dirs.append(simd_normalize(d))
            norms.append(nrm)
            radiusSum += simd_length(d)
        }
        directions = dirs
        normals = norms
        meanRadius = dirs.isEmpty ? 0.09 : radiusSum / Double(dirs.count)
    }

    /// A round head of `radius` around `center`, for tests and for practice without a scan.
    public init(sphereCenter: SIMD3<Double>, radius: Double, step: Double = 3) {
        center = sphereCenter
        var dirs = [SIMD3<Double>]()
        var pitch = 0.0
        while pitch <= 130 {
            let count = max(1, Int((360 * sin(pitch * .pi / 180) / step).rounded()))
            for k in 0..<count {
                dirs.append(HeadSphere.direction(yaw: -180 + 360 * Double(k) / Double(count), pitch: pitch))
            }
            pitch += step
        }
        directions = dirs
        normals = dirs
        meanRadius = radius
    }

    public var sampleCount: Int { directions.count }

    /// The spot whose surface faces `outward` best (the opposite of the cutter's into-scalp axis):
    /// the average direction of the few best-matching surface points, so it doesn't jump vertex to vertex.
    public func spotFacing(_ outward: SIMD3<Double>) -> (spot: Spot, errorDeg: Double)? {
        guard !normals.isEmpty, simd_length(outward) > 1e-9 else { return nil }
        let o = simd_normalize(outward)
        var best = [(dot: Double, index: Int)]()
        let keep = 6
        for i in normals.indices {
            let d = simd_dot(normals[i], o)
            if best.count < keep {
                best.append((d, i))
                best.sort { $0.dot > $1.dot }
            } else if d > best[keep - 1].dot {
                best[keep - 1] = (d, i)
                best.sort { $0.dot > $1.dot }
            }
        }
        var sum = SIMD3<Double>.zero
        for b in best { sum += directions[b.index] }
        let errorDeg = acos(max(-1, min(1, best[0].dot))) * 180 / .pi
        return (HeadSphere.spot(sum), errorDeg)
    }
}
