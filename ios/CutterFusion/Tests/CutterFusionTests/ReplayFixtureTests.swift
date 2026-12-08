//
//  ReplayFixtureTests.swift
//  CutterFusionTests
//
//  Writes a synthetic recording in the app's CSV format, for checking FusionReplay:
//    REPLAY_FIXTURE_DIR=/some/folder swift test --filter ReplayFixtureTests
//    swift run FusionReplay /some/folder/cutter-log-v2.csv /some/folder/cutter-imu.csv /some/folder/imu-mount.json
//  Skipped unless REPLAY_FIXTURE_DIR is set.
//

import CutterFusion
import Foundation
import simd
import XCTest

final class ReplayFixtureTests: XCTestCase {
    func testWriteFixture() throws {
        guard let dir = ProcessInfo.processInfo.environment["REPLAY_FIXTURE_DIR"] else {
            throw XCTSkip("REPLAY_FIXTURE_DIR not set")
        }
        var rng = SeededRandom(5)
        let sim = Simulation(bodyToIMU: rng.rotation(), imuWorldToCamera: rng.rotation(), motion: Simulation.figureEight())
        var noise = SeededRandom(9)
        let run = "fixture"
        var imu = "run,phone_t,arrival_t,board_us,qw,qx,qy,qz,ax,ay,az,lx,ly,lz,gx,gy,gz,cal\n"
        var t = 0.0
        while t <= 12 {
            let s = sim.imuSample(t, noise: &noise, accelNoise: 0.03, bias: Vec3(0.02, -0.01, 0.015))
            let q = [s.q.real, s.q.imag.x, s.q.imag.y, s.q.imag.z].map { Int(($0 * 16384).rounded()) }
            let a = [s.acceleration.x, s.acceleration.y, s.acceleration.z].map { Int(($0 * 100).rounded()) }
            let l = [s.linearAcceleration.x, s.linearAcceleration.y, s.linearAcceleration.z].map { Int(($0 * 100).rounded()) }
            let g = [s.gyro.x, s.gyro.y, s.gyro.z].map { Int(($0 * 180 / .pi * 16).rounded()) }
            imu += ([run, String(format: "%.4f", t), String(format: "%.4f", t), "\(Int(t * 1e6))"]
                    + (q + a + l + g).map(String.init) + ["255"]).joined(separator: ",") + "\n"
            t += 0.01
        }
        var log = "run,phone_t,used,rms_px,cam_x_mm,cam_y_mm,cam_z_mm,cam_qx,cam_qy,cam_qz,cam_qw\n"
        t = 0.005
        while t <= 12 {
            let m = sim.tag(t, noise: &noise, position: 0.001, rotation: 0.3 * .pi / 180)
            let q = simd_quatd(m.rotation).vector
            log += [run, String(format: "%.4f", t), "2", "0.6",
                    String(format: "%.3f", m.origin.x * 1000), String(format: "%.3f", m.origin.y * 1000),
                    String(format: "%.3f", m.origin.z * 1000),
                    String(format: "%.6f", q.x), String(format: "%.6f", q.y), String(format: "%.6f", q.z),
                    String(format: "%.6f", q.w)].joined(separator: ",") + "\n"
            t += 1.0 / 30
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try Data(imu.utf8).write(to: URL(fileURLWithPath: dir).appending(path: "cutter-imu.csv"))
        try Data(log.utf8).write(to: URL(fileURLWithPath: dir).appending(path: "cutter-log-v2.csv"))
        try JSONEncoder().encode(sim.mount).write(to: URL(fileURLWithPath: dir).appending(path: "imu-mount.json"))
    }
}
