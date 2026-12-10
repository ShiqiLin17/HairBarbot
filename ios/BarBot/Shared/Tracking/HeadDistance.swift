//
//  HeadDistance.swift
//  BarBot / HairBarbot (shared)
//
//  Signed distance from points to the fitted head's surface, and the surface plane under a point
//  (for the force-pad contacts in the cutter fusion). Moved here from BarBot's CutterTrackState.
//

import Foundation
import simd
import StandardCyborgFusion

/// Signed distance from points to the fitted head's surface.
nonisolated final class HeadDistance: @unchecked Sendable {
    private let surface: SCHeadSurfaceCheck
    /// Points farther than this from the head get no distance.
    static let gate: Float = 0.08

    init(shape: Data) throws {
        let model = try HeadModelLoader.shared.get()
        surface = SCHeadSurfaceCheck(model: model, shape: shape)
    }

    /// Signed distances (meters, + = outside), nil where the point is farther than `gate`.
    func distances(_ points: [SIMD3<Float>]) -> [Float?] {
        guard !points.isEmpty else { return [] }
        var packed = [Float]()
        packed.reserveCapacity(points.count * 3)
        for p in points { packed += [p.x, p.y, p.z] }
        let distanceData = NSMutableData(), regionData = NSMutableData()
        surface.measure(points: packed.withUnsafeBufferPointer { Data(buffer: $0) }, gate: Self.gate,
                        distances: distanceData, regions: regionData)
        let distances = (distanceData as Data).floats
        let regions = [UInt8](regionData as Data)
        guard distances.count == points.count, regions.count == points.count else {
            return Array(repeating: nil, count: points.count)
        }
        return (0..<points.count).map { i in
            regions[i] == 0 || !distances[i].isFinite ? nil : distances[i]   // 0 = SCHeadRegionNone
        }
    }

    /// For each point: the nearest head surface point, the outward normal there, and the signed
    /// distance (head space). The normal is the slope of the signed distance, by finite differences
    /// (2 mm steps). Nil where the head is out of reach or the slope is unclear (an edge or a gap).
    func planes(_ points: [SIMD3<Float>]) -> [(point: SIMD3<Float>, normal: SIMD3<Float>, distance: Float)?] {
        let h: Float = 0.002
        var all = [SIMD3<Float>]()
        all.reserveCapacity(points.count * 7)
        for p in points {
            all.append(p)
            for axis in 0..<3 {
                var step = SIMD3<Float>.zero
                step[axis] = h
                all.append(p + step)
                all.append(p - step)
            }
        }
        let d = distances(all)
        return points.indices.map { i in
            let base = i * 7
            guard let d0 = d[base] else { return nil }
            var slope = SIMD3<Float>.zero
            for axis in 0..<3 {
                guard let plus = d[base + 1 + 2 * axis], let minus = d[base + 2 + 2 * axis] else { return nil }
                slope[axis] = (plus - minus) / (2 * h)
            }
            let length = simd_length(slope)
            guard length > 0.5, length < 1.5 else { return nil }   // a distance's slope is 1
            let n = slope / length
            return (points[i] - d0 * n, n, d0)
        }
    }
}
