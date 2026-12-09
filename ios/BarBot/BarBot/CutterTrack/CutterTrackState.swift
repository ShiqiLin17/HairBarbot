//
//  CutterTrackState.swift
//  BarBot
//
//  What the Cutter Track tab shows, the guard-to-scalp measurement, and the test recorder.
//

import Foundation
import Observation
import CutterFusion
import simd
import StandardCyborgFusion

/// Where the cutter pose on screen comes from right now.
enum CutterSource: String {
    case tags = "TAGS"          // tags only (IMU fusion off or no IMU): a tag pose in the last 0.5 s
    case fused = "TAGS+IMU"     // IMU fusion, tags seen in the last 0.15 s
    case imu = "IMU"            // IMU fusion coasting without tags, drawn fading as uncertainty grows
    case stale = "STALE"        // tags only: no tag for 0.5–3 s, held at the last pose, drawn faded
    case lost = "LOST"          // hidden (no tags for too long, or too uncertain)

    /// Tags are being seen right now.
    var hasTags: Bool { self == .tags || self == .fused }
}

@Observable
final class CutterTrackState {
    enum FaceStatus: Equatable {
        case starting, unsupported, noFace, tracking
        case failed(String)
    }

    var faceStatus: FaceStatus = .starting
    var arFramesPerSecond = 0.0
    var arCount = 0
    var arCountStart = Date()

    // Head (same pipeline as the Track tab)
    var headWorld: simd_float4x4?
    var fixCorrection: simd_float4x4?
    var fixUpdated = Date.distantPast
    var fixRms: Float = 0
    var fixOn = true
    var smoothOn = true

    // Cutter
    var source: CutterSource = .lost
    var cutterWorld: simd_float4x4?
    var lastFixTime: TimeInterval = -.infinity
    var tagsSeen: [Int] = []          // IDs in the last picture (used or not)
    var tagsUsed: [Int] = []          // IDs that went into the pose
    var rmsPx = 0.0
    var ambiguous = false
    var agreeMm: Double?
    var agreeDeg: Double?
    var detectMs = 0.0
    var solveMs = 0.0
    var detectionsPerSecond = 0.0
    var posesPerSecond = 0.0
    var detectCount = 0
    var poseCount = 0
    var detectCountStart = Date()
    var imageSize: SIMD2<Int> = .zero
    /// The newest raw tag pose (world), for the faint "raw tags" ghost.
    var rawTagWorld: simd_float4x4?
    var rawTagTime: TimeInterval = -.infinity

    // IMU fusion
    var fusionOn = true
    var imuPerSecond = 0.0
    var imuDropped = 0
    var imuCalibration: UInt8?         // the chip's own calibration status byte
    var imuClockOffsetMs: Double?
    var mount: MountCalibration = .uncalibrated
    /// Guard position uncertainty (m) and orientation uncertainty (°) of the shown pose.
    var sigmaPosition: Double?
    var sigmaRotationDeg: Double?
    var sinceTag: Double?
    /// The latest jump when tags came back after ≥ 0.25 s without (= error while coasting).
    var reacquire: TagInnovation?
    var rejectedTags = 0
    var fusionRestarts = 0
    /// Why fusion isn't running (nil = running or off).
    var fusionBlocked: String?
    /// Calibrate IMU in progress (nil = not running): instruction, hint, finished/failed.
    var calibrationText: String?
    var calibrationHint: String?
    var calibrationCanSkip = false
    var calibrationDone = false

    /// Guard length the cutter reports (mm), nil when not connected (drawn at home, 1/2").
    var guardLengthMm: Double?
    /// Smallest guard-to-scalp distance (meters, + = outside the head), nil without a head or pose.
    var guardDistance: Float?
    /// Force sensors (raw) from the cutter, if connected.
    var forceMax: Int?
    /// All three pads, raw (CutterGeometry.forcePads order), if connected.
    var forceRaw: [Int]?
    /// Some pad is pressed.
    var contact = false
    /// Each pad pressed (CutterGeometry.forcePads order).
    var padsPressed: [Bool] = [false, false, false]
    /// The latest contact update: each pressed pad's distance to the head BEFORE it (mm, + = outside).
    var contactInnovation: ContactInnovation?

    var thermal: ProcessInfo.ThermalState = .nominal

    // Test recording
    var recorder: CutterRecorder?
    var recordProgress = 0.0
}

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

/// Records 10 seconds of cutter tracking, appends it to TrackLogs/cutter-log-v2.csv (one row per
/// tag picture: raw tag pose, fused pose) TrackLogs/cutter-imu-v2.csv (every IMU sample, with the force pads) and
/// TrackLogs/cutter-contact.csv (every pressed pad sent to the filter), and sums
/// it up. The two files share the run id, so a session can be replayed through CutterFusion.
final class CutterRecorder {
    struct IMURow {
        var line: CutterIMULine
        var time: Double            // mapped phone time (the filter's)
        var pressed: [Bool]?        // force pads pressed after this sample (ForceContact)
    }

    /// One pressed pad in a contact update (for replay and the touch test).
    struct ContactRow {
        var time: Double
        var pad: ContactPad
        var distanceMm: Double      // before the update (+ = outside the head)
        var accepted: Bool
    }

    struct Row {
        var time: TimeInterval
        var tags: Int
        var used: Int
        var ok: Bool
        var rmsPx: Double
        var agreeMm: Double?
        var agreeDeg: Double?
        var detectMs: Double
        var cutter: simd_float4x4?      // world
        var cutterInHead: simd_float4x4?
        var guardMm: Float?             // millimeters
        var guardLengthMm: Double?      // guard length the cutter reported
        var force: Int?
        var contact: Bool
        // IMU fusion
        var cameraRotation: simd_double3x3?   // raw tag pose, real camera frame (for replay)
        var cameraOrigin: SIMD3<Double>?
        var fused: simd_float4x4?             // fused pose (world) at this picture's time
        var fusedInHead: simd_float4x4?
        var sigmaMm: Double?
        var source: String
    }

    let label: String
    let duration: TimeInterval = 10
    private(set) var rows: [Row] = []
    private(set) var imuRows: [IMURow] = []
    private(set) var contactRows: [ContactRow] = []
    /// Tag re-acquisitions after a gap (innovation = coasting error).
    private(set) var reacquires: [TagInnovation] = []
    private var start: TimeInterval?

    init(label: String) { self.label = label }

    /// Adds a row; returns the fraction done (1 = finished).
    func add(_ row: Row) -> Double {
        if start == nil { start = row.time }
        rows.append(row)
        return min(1, (row.time - (start ?? row.time)) / duration)
    }

    func addIMU(_ row: IMURow) { if start != nil { imuRows.append(row) } }

    func addReacquire(_ r: TagInnovation) { if start != nil { reacquires.append(r) } }

    func addContact(_ measurement: ContactMeasurement, innovation: ContactInnovation) {
        guard start != nil else { return }
        for pad in measurement.pads {
            guard let mm = innovation.distancesMm.first(where: { $0.id == pad.id })?.mm else { continue }
            contactRows.append(ContactRow(time: measurement.time, pad: pad, distanceMm: mm,
                                          accepted: innovation.accepted))
        }
    }

    static var folder: URL { URL.documentsDirectory.appending(path: "TrackLogs", directoryHint: .isDirectory) }
    static var logURL: URL { folder.appending(path: "cutter-log-v2.csv") }
    /// v2: force pads added (f1 f2 f3 raw, pressed as 3 bits: 1 = forcePads[0], 2 = [1], 4 = [2]).
    static var imuURL: URL { folder.appending(path: "cutter-imu-v2.csv") }
    static var contactURL: URL { folder.appending(path: "cutter-contact.csv") }

    private static func append(_ text: String, to url: URL) {
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    /// Writes the rows and returns a plain-text summary.
    func finish() -> String {
        let url = Self.logURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = ""
        if !FileManager.default.fileExists(atPath: url.path) {
            text += "run,label,t,phone_t,tags,used,ok,rms_px,agree_mm,agree_deg,detect_ms,"
                + "x_mm,y_mm,z_mm,qx,qy,qz,qw,hx_mm,hy_mm,hz_mm,guard_mm,force,contact,"
                + "cam_x_mm,cam_y_mm,cam_z_mm,cam_qx,cam_qy,cam_qz,cam_qw,"
                + "fx_mm,fy_mm,fz_mm,fqx,fqy,fqz,fqw,fhx_mm,fhy_mm,fhz_mm,sigma_mm,source,guard_len_mm\n"
        }
        let run = ISO8601DateFormatter().string(from: Date())
        let t0 = rows.first?.time ?? 0
        func f(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "" }
        func xyz(_ m: simd_float4x4?) -> [String] {
            guard let m else { return ["", "", ""] }
            return [m.columns.3.x, m.columns.3.y, m.columns.3.z].map { f(Double($0) * 1000) }
        }
        func quat(_ m: simd_float4x4?) -> [String] {
            guard let m else { return ["", "", "", ""] }
            let q = simd_quatf(Self.rotation(m)).vector
            return [q.x, q.y, q.z, q.w].map { f(Double($0)) }
        }
        for r in rows {
            let camT = r.cameraOrigin.map { [$0.x, $0.y, $0.z].map { f($0 * 1000) } } ?? ["", "", ""]
            let camQ = r.cameraRotation.map { m -> [String] in
                let q = simd_quatd(m).vector
                return [q.x, q.y, q.z, q.w].map { String(format: "%.6f", $0) }
            } ?? ["", "", "", ""]
            var cols: [String] = [
                run, label, f(r.time - t0), String(format: "%.4f", r.time), "\(r.tags)", "\(r.used)", r.ok ? "1" : "0",
                f(r.rmsPx), f(r.agreeMm), f(r.agreeDeg), f(r.detectMs),
            ]
            cols += xyz(r.cutter) + quat(r.cutter) + xyz(r.cutterInHead)
            cols += [f(r.guardMm.map(Double.init)), r.force.map(String.init) ?? "", r.contact ? "1" : "0"]
            cols += camT + camQ + xyz(r.fused) + quat(r.fused) + xyz(r.fusedInHead) + [f(r.sigmaMm), r.source, f(r.guardLengthMm)]
            text += cols.joined(separator: ",") + "\n"
        }
        Self.append(text, to: url)

        // Every IMU sample in the recording, raw (BNO055 units) + the phone times
        if !imuRows.isEmpty {
            var imuText = ""
            if !FileManager.default.fileExists(atPath: Self.imuURL.path) {
                imuText += "run,phone_t,arrival_t,board_us,qw,qx,qy,qz,ax,ay,az,lx,ly,lz,gx,gy,gz,cal,f1,f2,f3,pressed\n"
            }
            for row in imuRows {
                let l = row.line
                let ints = (l.q + l.acceleration + l.linear + l.gyro).map(String.init)
                let force = l.force?.map(String.init) ?? ["", "", ""]
                let mask = row.pressed.map { p in String(p.enumerated().reduce(0) { $0 | ($1.element ? 1 << $1.offset : 0) }) } ?? ""
                imuText += ([run, String(format: "%.4f", row.time), String(format: "%.4f", l.arrival), "\(l.boardMicros)"]
                            + ints + ["\(l.calibration)"] + force + [mask]).joined(separator: ",") + "\n"
            }
            Self.append(imuText, to: Self.imuURL)
        }

        // Every pressed pad in a contact update: the plane it was pulled onto (camera frame C) and
        // its distance before the update. FusionReplay --contacts reads this.
        if !contactRows.isEmpty {
            var contactText = ""
            if !FileManager.default.fileExists(atPath: Self.contactURL.path) {
                contactText += "run,phone_t,pad,bx_mm,by_mm,bz_mm,sx_mm,sy_mm,sz_mm,nx,ny,nz,dist_mm,accepted\n"
            }
            for row in contactRows {
                let p = row.pad
                let mm = [p.padInBody.x, p.padInBody.y, p.padInBody.z, p.surfacePoint.x, p.surfacePoint.y, p.surfacePoint.z]
                    .map { String(format: "%.3f", $0 * 1000) }
                let n = [p.normal.x, p.normal.y, p.normal.z].map { String(format: "%.5f", $0) }
                contactText += ([run, String(format: "%.4f", row.time), "\(p.id)"] + mm + n
                                + [String(format: "%.3f", row.distanceMm), row.accepted ? "1" : "0"])
                    .joined(separator: ",") + "\n"
            }
            Self.append(contactText, to: Self.contactURL)
        }
        return summary()
    }

    private static func rotation(_ m: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                      SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                      SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }

    func summary() -> String {
        guard let first = rows.first, let last = rows.last else { return "No pictures were processed." }
        var lines = [String]()
        let seconds = max(0.001, last.time - first.time)
        let good = rows.filter(\.ok)
        lines.append(String(format: "%d pictures in %.1f s (%.0f/s); pose in %.0f%% of them.",
                            rows.count, seconds, Double(rows.count) / seconds,
                            100 * Double(good.count) / Double(rows.count)))
        let ms = rows.map(\.detectMs).sorted()
        lines.append(String(format: "Detection: median %.1f ms, slowest %.1f ms.", ms[ms.count / 2], ms.last ?? 0))
        // Steadiness: spread of the cutter pose (relative to the head if there was one, else to the phone)
        let inHead = good.compactMap(\.cutterInHead)
        let useHead = !good.isEmpty && inHead.count >= good.count / 2
        let poses = useHead ? inHead : good.compactMap(\.cutter)
        let frameName = useHead ? "head" : "phone"
        if poses.count >= 5 {
            let positions = poses.map { SIMD3($0.columns.3.x, $0.columns.3.y, $0.columns.3.z) }
            let mean = positions.reduce(.zero, +) / Float(positions.count)
            let sd = sqrt(positions.map { simd_length_squared($0 - mean) }.reduce(0, +) / Float(positions.count))
            let q0 = simd_quatf(Self.rotation(poses[0]))
            let angles = poses.map { (q0.inverse * simd_quatf(Self.rotation($0))).angle * 180 / .pi }
            let meanAngle = angles.reduce(0, +) / Float(angles.count)
            let sdAngle = sqrt(angles.map { ($0 - meanAngle) * ($0 - meanAngle) }.reduce(0, +) / Float(angles.count))
            lines.append(String(format: "Spread (vs %@): position %.2f mm rms, angle %.2f° rms.", frameName, sd * 1000, sdAngle))
        }
        let agree = good.compactMap(\.agreeMm)
        if !agree.isEmpty {
            let deg = good.compactMap(\.agreeDeg)
            lines.append(String(format: "Two+ tags in %d pictures: tags agree to %.1f mm / %.1f° (median).",
                                agree.count, agree.sorted()[agree.count / 2], deg.sorted()[deg.count / 2]))
        }
        let touching = good.filter(\.contact).compactMap(\.guardMm)
        if !touching.isEmpty {
            let s = touching.sorted()
            lines.append(String(format: "Force sensors touching in %d pictures: guard-to-scalp median %.1f mm (%.1f … %.1f).",
                                s.count, s[s.count / 2], s.first!, s.last!))
        } else {
            let all = good.compactMap(\.guardMm).sorted()
            if !all.isEmpty {
                lines.append(String(format: "Guard-to-scalp median %.1f mm (no force-sensor contact recorded).",
                                    all[all.count / 2]))
            }
        }
        // Force-pad contact: each pressed pad's distance to the head BEFORE the contact update, i.e.
        // what tags + IMU alone said (honest even with the contact update on)
        if !contactRows.isEmpty {
            for pad in CutterGeometry.forcePads {
                let d = contactRows.filter { $0.pad.id == pad.index }.map(\.distanceMm).sorted()
                guard !d.isEmpty else { continue }
                let mean = d.reduce(0, +) / Double(d.count)
                lines.append(String(format: "Pad %@ pressed (%d updates): distance before update median %+.1f mm, mean %+.1f mm (%.1f … %.1f).",
                                    pad.name, d.count, d[d.count / 2], mean, d.first!, d.last!))
            }
            let rejected = contactRows.filter { !$0.accepted }.count
            if rejected > 0 { lines.append("Contact rows rejected (too far, or contact off): \(rejected).") }
        }
        // IMU fusion
        let fusedPoses = rows.compactMap { $0.fusedInHead ?? $0.fused }
        if fusedPoses.count >= 5, !imuRows.isEmpty {
            let positions = fusedPoses.map { SIMD3($0.columns.3.x, $0.columns.3.y, $0.columns.3.z) }
            let mean = positions.reduce(.zero, +) / Float(positions.count)
            let sd = sqrt(positions.map { simd_length_squared($0 - mean) }.reduce(0, +) / Float(positions.count))
            let q0 = simd_quatf(Self.rotation(fusedPoses[0]))
            let angles = fusedPoses.map { (q0.inverse * simd_quatf(Self.rotation($0))).angle * 180 / .pi }
            let meanAngle = angles.reduce(0, +) / Float(angles.count)
            let sdAngle = sqrt(angles.map { ($0 - meanAngle) * ($0 - meanAngle) }.reduce(0, +) / Float(angles.count))
            lines.append(String(format: "Fused (IMU) spread: position %.2f mm rms, angle %.2f° rms. %d IMU samples.",
                                sd * 1000, sdAngle, imuRows.count))
        }
        if !reacquires.isEmpty {
            let mm = reacquires.map(\.positionMm).sorted(), deg = reacquires.map(\.rotationDeg).sorted()
            let gaps = reacquires.map(\.gap).sorted()
            lines.append(String(format: "Tags back after a gap %d times (gap median %.2f s): jump median %.1f mm / %.1f°, worst %.1f mm / %.1f°.",
                                reacquires.count, gaps[gaps.count / 2], mm[mm.count / 2], deg[deg.count / 2],
                                mm.last!, deg.last!))
        }
        lines.append("Saved to TrackLogs/cutter-log-v2.csv" + (imuRows.isEmpty ? "." : ", cutter-imu-v2.csv" + (contactRows.isEmpty ? "." : " and cutter-contact.csv.")))
        return lines.joined(separator: "\n")
    }
}
