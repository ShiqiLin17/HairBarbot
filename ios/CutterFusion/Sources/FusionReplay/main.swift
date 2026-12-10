//
//  FusionReplay — replays a Cutter Track recording through the fusion filter on a Mac, with tag
//  dropouts cut in on purpose, and reports how far off the IMU-only pose is when the tags come back.
//
//  Files (copy them off the phone: Files app → BarBot → TrackLogs):
//    cutter-log-v2.csv   one row per tag picture (raw tag pose in cam_* columns)
//    cutter-imu-v2.csv   every IMU sample (raw BNO055 units, phone time already mapped; the older
//                        cutter-imu.csv works too)
//    cutter-contact.csv  optional: every pressed force pad sent to the filter (--contacts)
//    imu-mount.json      the saved Calibrate IMU result
//
//  swift run FusionReplay cutter-log-v2.csv cutter-imu.csv imu-mount.json [run id] [--contacts cutter-contact.csv]
//  With no run id, the newest run in the files is used. With --contacts, the pressed force pads
//  are fed in too (FUSION_USE_CONTACT=0 to compare without them).
//  Try other noise values with environment variables (see FusionConfig), e.g.
//    FUSION_BIAS_WALK=0.01 FUSION_ACCEL_NOISE=0.03 swift run FusionReplay …
//

import CutterFusion
import Foundation
import simd

struct CSV {
    let header: [String: Int]
    let rows: [[String]]

    init(path: String) throws {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        var lines = text.split(whereSeparator: \.isNewline).map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        guard !lines.isEmpty else { throw NSError(domain: "replay", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(path) is empty"]) }
        let names = lines.removeFirst()
        header = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        rows = lines
    }

    func value(_ row: [String], _ name: String) -> String? {
        guard let i = header[name], i < row.count, !row[i].isEmpty else { return nil }
        return row[i]
    }

    func double(_ row: [String], _ name: String) -> Double? { value(row, name).flatMap(Double.init) }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var args = CommandLine.arguments
var contactPath: String?
if let i = args.firstIndex(of: "--contacts") {
    guard i + 1 < args.count else { fail("--contacts needs a file") }
    contactPath = args[i + 1]
    args.removeSubrange(i...(i + 1))
}
guard args.count >= 4 else {
    fail("usage: FusionReplay <cutter-log-v2.csv> <cutter-imu.csv> <imu-mount.json> [run id] [--contacts cutter-contact.csv]")
}
let log: CSV, imuLog: CSV
do {
    log = try CSV(path: args[1])
    imuLog = try CSV(path: args[2])
} catch {
    fail("\(error.localizedDescription)")
}
guard let mountData = FileManager.default.contents(atPath: args[3]),
      let mount = try? JSONDecoder().decode(MountCalibration.self, from: mountData) else {
    fail("couldn't read the mount calibration \(args[3])")
}
var config = FusionConfig()
let env = ProcessInfo.processInfo.environment
func override(_ name: String, _ apply: (Double) -> Void) {
    if let v = env[name].flatMap(Double.init) { apply(v); print("\(name) = \(v)") }
}
override("FUSION_ACCEL_NOISE") { config.accelNoise = $0 }
override("FUSION_BIAS_WALK") { config.biasWalk = $0 }
override("FUSION_BIAS_INITIAL") { config.biasInitial = $0 }
override("FUSION_ALIGN_WALK_DEG") { config.alignWalk = $0 * .pi / 180 }
override("FUSION_VELOCITY_TAU") { config.velocityTau = $0 }
override("FUSION_CONTACT_SIGMA") { config.contactSigma = $0 }
override("FUSION_CONTACT_TARGET") { config.contactTarget = $0 }
override("FUSION_USE_CONTACT") { config.useContact = $0 != 0 }

let run = args.count >= 5 ? args[4] : (log.rows.compactMap { log.value($0, "run") }.max() ?? "")
print("run \(run)")

// Inputs, by time
enum Input {
    case imu(IMUSample)
    case tag(TagMeasurement)
    case contact(ContactMeasurement)
    var time: Double {
        switch self {
        case .imu(let s): s.time
        case .tag(let t): t.time
        case .contact(let c): c.time
        }
    }
}

var imuInputs: [Input] = []
for row in imuLog.rows where imuLog.value(row, "run") == run {
    guard let t = imuLog.double(row, "phone_t") else { continue }
    let ints = ["qw", "qx", "qy", "qz", "ax", "ay", "az", "lx", "ly", "lz", "gx", "gy", "gz"].compactMap {
        imuLog.value(row, $0).flatMap { Int($0) }
    }
    guard ints.count == 13, let cal = imuLog.value(row, "cal").flatMap({ UInt8($0) }) else { continue }
    let s = IMUSample(time: t, rawQ: Array(ints[0..<4]), rawAcc: Array(ints[4..<7]), rawLinear: Array(ints[7..<10]),
                      rawGyro: Array(ints[10..<13]), calibration: cal)
    imuInputs.append(.imu(s))
}

var tags: [TagMeasurement] = []
for row in log.rows where log.value(row, "run") == run {
    guard let t = log.double(row, "phone_t"),
          let x = log.double(row, "cam_x_mm"), let y = log.double(row, "cam_y_mm"), let z = log.double(row, "cam_z_mm"),
          let qx = log.double(row, "cam_qx"), let qy = log.double(row, "cam_qy"), let qz = log.double(row, "cam_qz"),
          let qw = log.double(row, "cam_qw") else { continue }
    let rotation = Mat3(simd_normalize(Quat(ix: qx, iy: qy, iz: qz, r: qw)))
    tags.append(TagMeasurement(time: t, rotation: rotation, origin: Vec3(x, y, z) / 1000,
                               tagsUsed: Int(log.value(row, "used") ?? "1") ?? 1,
                               rmsPx: log.double(row, "rms_px") ?? 1, ambiguous: false))
}
// Pressed force pads (one row per pad; rows with the same phone_t are one contact)
var contactInputs: [Input] = []
if let contactPath {
    let contactLog: CSV
    do { contactLog = try CSV(path: contactPath) } catch { fail("\(error.localizedDescription)") }
    var byTime: [Double: [ContactPad]] = [:]
    for row in contactLog.rows where contactLog.value(row, "run") == run {
        let names = ["bx_mm", "by_mm", "bz_mm", "sx_mm", "sy_mm", "sz_mm", "nx", "ny", "nz"]
        let v = names.compactMap { contactLog.double(row, $0) }
        guard let t = contactLog.double(row, "phone_t"), v.count == 9 else { continue }
        let pad = ContactPad(id: Int(contactLog.value(row, "pad") ?? "0") ?? 0,
                             padInBody: Vec3(v[0], v[1], v[2]) / 1000, surfacePoint: Vec3(v[3], v[4], v[5]) / 1000,
                             normal: Vec3(v[6], v[7], v[8]))
        byTime[t, default: []].append(pad)
    }
    contactInputs = byTime.map { .contact(ContactMeasurement(time: $0.key, pads: $0.value)) }
    print("\(contactInputs.count) contacts (force pads pressed)")
}

guard !imuInputs.isEmpty, tags.count >= 10 else {
    fail("run \(run): \(imuInputs.count) IMU samples and \(tags.count) tag poses; need both")
}
let start = max(imuInputs.first!.time, tags.first!.time) + 1.0   // let the filter settle first
let end = min(imuInputs.last!.time, tags.last!.time)
print(String(format: "%d IMU samples, %d tag poses, %.1f s", imuInputs.count, tags.count, end - start + 1))

func median(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[v.count / 2] }
func p90(_ v: [Double]) -> Double { v.isEmpty ? .nan : v.sorted()[min(v.count - 1, Int(Double(v.count) * 0.9))] }

print("gap s   n   pos median / 90%   rot median / 90%   error/σ median")
for gap in [0.25, 0.5, 1.0, 2.0] {
    var posErrors: [Double] = [], rotErrors: [Double] = [], ratios: [Double] = []
    var gapStart = start
    while gapStart + gap + 0.2 < end {
        let gapEnd = gapStart + gap
        // The first tag after the gap is held out and compared with the prediction
        guard let check = tags.first(where: { $0.time > gapEnd }) else { break }
        let filter = CutterFusionFilter(config: config, mount: mount)
        let kept = tags.filter { $0.time < gapStart }.map(Input.tag)
        let inputs = (imuInputs.filter { $0.time <= check.time } + kept
                      + contactInputs.filter { $0.time <= check.time }).sorted { $0.time < $1.time }
        for input in inputs {
            switch input {
            case .imu(let s): filter.addIMU(s)
            case .tag(let t): filter.addTag(t)
            case .contact(let c): filter.addContact(c)
            }
        }
        if let e = filter.estimate(at: check.time) {
            let pos = simd_length(e.origin - check.origin)
            posErrors.append(pos * 1000)
            rotErrors.append(rotationAngle(e.rotation, check.rotation) * 180 / .pi)
            ratios.append(pos / max(e.sigmaPosition, 1e-6))
        }
        gapStart += max(1.5, gap + 0.5)
    }
    print(String(format: "%4.2f  %3d   %6.1f / %6.1f mm   %5.2f / %5.2f°      %.2f", gap, posErrors.count,
                 median(posErrors), p90(posErrors), median(rotErrors), p90(rotErrors), median(ratios)))
}
print("error/σ near 1 = the filter's uncertainty is honest; well above 1 = it's overconfident (raise noise values).")
