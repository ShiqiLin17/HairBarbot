//
//  Math.swift
//  CutterFusion
//
//  Small math helpers: rotations (exp/log), a dense matrix for the Kalman filter, a symmetric
//  eigen-solver, best-fit rotation from vector pairs (Horn) and rotation averaging.
//

import Foundation
import simd

public typealias Vec3 = SIMD3<Double>
public typealias Mat3 = simd_double3x3
public typealias Quat = simd_quatd

public extension Mat3 {
    static let identity = Mat3(diagonal: Vec3(1, 1, 1))
}

/// v× as a matrix: skew(a) * b == cross(a, b).
public func skew(_ v: Vec3) -> Mat3 {
    Mat3(rows: [Vec3(0, -v.z, v.y), Vec3(v.z, 0, -v.x), Vec3(-v.y, v.x, 0)])
}

/// Rotation vector (axis × angle, radians) → rotation matrix.
public func expSO3(_ w: Vec3) -> Mat3 {
    let angle = simd_length(w)
    if angle < 1e-12 { return Mat3.identity + skew(w) }
    return Mat3(Quat(angle: angle, axis: w / angle))
}

/// Rotation matrix → rotation vector (axis × angle, radians, angle in 0...π).
public func logSO3(_ r: Mat3) -> Vec3 {
    var q = Quat(r)
    if q.real < 0 { q = Quat(real: -q.real, imag: -q.imag) }
    let s = simd_length(q.imag)
    if s < 1e-12 { return 2 * q.imag }
    return q.imag / s * (2 * atan2(s, q.real))
}

/// Angle between two rotations, radians.
public func rotationAngle(_ a: Mat3, _ b: Mat3) -> Double {
    simd_length(logSO3(a * b.transpose))
}

/// Re-orthonormalizes a nearly-rotation matrix (keeps products from drifting).
public func orthonormalized(_ r: Mat3) -> Mat3 {
    Mat3(simd_normalize(Quat(r)))
}

// MARK: - Dense matrix (row-major), small sizes only

public struct Mat: Equatable {
    public let rows: Int
    public let cols: Int
    public var a: [Double]

    public init(_ rows: Int, _ cols: Int, _ value: Double = 0) {
        self.rows = rows
        self.cols = cols
        a = [Double](repeating: value, count: rows * cols)
    }

    public static func identity(_ n: Int) -> Mat {
        var m = Mat(n, n)
        for i in 0..<n { m[i, i] = 1 }
        return m
    }

    public subscript(i: Int, j: Int) -> Double {
        get { a[i * cols + j] }
        set { a[i * cols + j] = newValue }
    }

    public var transposed: Mat {
        var t = Mat(cols, rows)
        for i in 0..<rows { for j in 0..<cols { t[j, i] = self[i, j] } }
        return t
    }

    public static func * (x: Mat, y: Mat) -> Mat {
        precondition(x.cols == y.rows)
        var out = Mat(x.rows, y.cols)
        x.a.withUnsafeBufferPointer { xa in
            y.a.withUnsafeBufferPointer { ya in
                out.a.withUnsafeMutableBufferPointer { oa in
                    for i in 0..<x.rows {
                        for k in 0..<x.cols {
                            let v = xa[i * x.cols + k]
                            if v == 0 { continue }
                            for j in 0..<y.cols { oa[i * y.cols + j] += v * ya[k * y.cols + j] }
                        }
                    }
                }
            }
        }
        return out
    }

    public static func + (x: Mat, y: Mat) -> Mat {
        var out = x
        for i in 0..<out.a.count { out.a[i] += y.a[i] }
        return out
    }

    public static func - (x: Mat, y: Mat) -> Mat {
        var out = x
        for i in 0..<out.a.count { out.a[i] -= y.a[i] }
        return out
    }

    public static func * (s: Double, x: Mat) -> Mat {
        var out = x
        for i in 0..<out.a.count { out.a[i] *= s }
        return out
    }

    /// Matrix × vector.
    public func times(_ v: [Double]) -> [Double] {
        precondition(v.count == cols)
        var out = [Double](repeating: 0, count: rows)
        for i in 0..<rows { for j in 0..<cols { out[i] += self[i, j] * v[j] } }
        return out
    }

    /// Writes a 3×3 block with its top-left corner at (i, j).
    public mutating func setBlock(_ i: Int, _ j: Int, _ m: Mat3) {
        for r in 0..<3 { for c in 0..<3 { self[i + r, j + c] = m[c][r] } }
    }

    /// Reads the 3×3 block with its top-left corner at (i, j).
    public func block(_ i: Int, _ j: Int) -> Mat3 {
        var m = Mat3()
        for r in 0..<3 { for c in 0..<3 { m[c][r] = self[i + r, j + c] } }
        return m
    }

    /// (A + Aᵀ)/2: keeps a covariance symmetric against rounding.
    public mutating func symmetrize() {
        precondition(rows == cols)
        for i in 0..<rows {
            for j in (i + 1)..<cols where j < cols {
                let v = (self[i, j] + self[j, i]) / 2
                self[i, j] = v
                self[j, i] = v
            }
        }
    }

    /// Inverse by Gauss-Jordan with partial pivoting. Nil if singular.
    public func inverse() -> Mat? {
        precondition(rows == cols)
        let n = rows
        var m = self
        var inv = Mat.identity(n)
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<max(n, col + 1) where abs(m[r, col]) > abs(m[pivot, col]) { pivot = r }
            if abs(m[pivot, col]) < 1e-300 { return nil }
            if pivot != col {
                for j in 0..<n {
                    m.a.swapAt(col * n + j, pivot * n + j)
                    inv.a.swapAt(col * n + j, pivot * n + j)
                }
            }
            let d = m[col, col]
            for j in 0..<n { m[col, j] /= d; inv[col, j] /= d }
            for r in 0..<n where r != col {
                let f = m[r, col]
                if f == 0 { continue }
                for j in 0..<n { m[r, j] -= f * m[col, j]; inv[r, j] -= f * inv[col, j] }
            }
        }
        return inv
    }
}

// MARK: - Symmetric eigen-solver (cyclic Jacobi)

/// Eigenvalues and eigenvectors (columns of `vectors`) of a symmetric matrix, sorted largest first.
public func symmetricEigen(_ input: Mat) -> (values: [Double], vectors: Mat) {
    precondition(input.rows == input.cols)
    let n = input.rows
    var a = input
    var v = Mat.identity(n)
    for _ in 0..<100 {
        var off = 0.0
        for i in 0..<n { for j in 0..<n where i != j { off += a[i, j] * a[i, j] } }
        if off < 1e-22 { break }
        for p in 0..<n {
            for q in (p + 1)..<n where q < n {
                if abs(a[p, q]) < 1e-300 { continue }
                let theta = (a[q, q] - a[p, p]) / (2 * a[p, q])
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + sqrt(theta * theta + 1))
                let c = 1 / sqrt(t * t + 1)
                let s = t * c
                for k in 0..<n {
                    let akp = a[k, p], akq = a[k, q]
                    a[k, p] = c * akp - s * akq
                    a[k, q] = s * akp + c * akq
                }
                for k in 0..<n {
                    let apk = a[p, k], aqk = a[q, k]
                    a[p, k] = c * apk - s * aqk
                    a[q, k] = s * apk + c * aqk
                }
                for k in 0..<n {
                    let vkp = v[k, p], vkq = v[k, q]
                    v[k, p] = c * vkp - s * vkq
                    v[k, q] = s * vkp + c * vkq
                }
            }
        }
    }
    let order = (0..<n).sorted { a[$0, $0] > a[$1, $1] }
    var vectors = Mat(n, n)
    for (newCol, oldCol) in order.enumerated() { for r in 0..<n { vectors[r, newCol] = v[r, oldCol] } }
    return (order.map { a[$0, $0] }, vectors)
}

// MARK: - Rotation fitting

/// The rotation R that best maps `from[k]` onto `to[k]` (least squares, Horn's quaternion method).
public func bestRotation(from: [Vec3], to: [Vec3], weights: [Double]? = nil) -> Mat3 {
    precondition(from.count == to.count)
    var s = Mat3()   // s[c][r] = Σ w · from_r · to_c  (r = from component, c = to component)
    for k in 0..<from.count {
        let w = weights?[k] ?? 1
        for r in 0..<3 { for c in 0..<3 { s[c][r] += w * from[k][r] * to[k][c] } }
    }
    func S(_ r: Int, _ c: Int) -> Double { s[c][r] }
    let (xx, xy, xz) = (S(0, 0), S(0, 1), S(0, 2))
    let (yx, yy, yz) = (S(1, 0), S(1, 1), S(1, 2))
    let (zx, zy, zz) = (S(2, 0), S(2, 1), S(2, 2))
    var n = Mat(4, 4)
    let rowsN: [[Double]] = [
        [xx + yy + zz, yz - zy, zx - xz, xy - yx],
        [yz - zy, xx - yy - zz, xy + yx, zx + xz],
        [zx - xz, xy + yx, -xx + yy - zz, yz + zy],
        [xy - yx, zx + xz, yz + zy, -xx - yy + zz],
    ]
    for i in 0..<4 { for j in 0..<4 { n[i, j] = rowsN[i][j] } }
    let e = symmetricEigen(n)
    let q = Quat(ix: e.vectors[1, 0], iy: e.vectors[2, 0], iz: e.vectors[3, 0], r: e.vectors[0, 0])
    return Mat3(simd_normalize(q))
}

/// Average of rotations (the quaternion average that minimizes the chordal distance).
public func averageRotation(_ rotations: [Mat3], weights: [Double]? = nil) -> Mat3 {
    var m = Mat(4, 4)
    for (k, r) in rotations.enumerated() {
        let q = simd_normalize(Quat(r)).vector   // (ix, iy, iz, r)
        let w = weights?[k] ?? 1
        for i in 0..<4 { for j in 0..<4 { m[i, j] += w * q[i] * q[j] } }
    }
    let e = symmetricEigen(m)
    let q = Quat(vector: SIMD4(e.vectors[0, 0], e.vectors[1, 0], e.vectors[2, 0], e.vectors[3, 0]))
    return Mat3(simd_normalize(q))
}
