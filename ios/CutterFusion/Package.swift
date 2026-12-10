// swift-tools-version:5.9
// IMU + AprilTag fusion for BarBot's Cutter Track tab, and HaircutControl (the haircut loop's logic). Pure Swift + simd (no ARKit), so it can be
// tested on a Mac: `cd ios/CutterFusion && swift test`.
// Replay a recording from the phone (TrackLogs/ in the BarBot app's files):
//   swift run FusionReplay <cutter-log-v2.csv> <cutter-imu-v2.csv> <imu-mount.json> [run id] [--contacts cutter-contact.csv]
import PackageDescription

let package = Package(
    name: "CutterFusion",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CutterFusion", targets: ["CutterFusion"]),
        .library(name: "HaircutControl", targets: ["HaircutControl"]),
        .executable(name: "FusionReplay", targets: ["FusionReplay"]),
    ],
    targets: [
        .target(name: "CutterFusion"),
        .executableTarget(name: "FusionReplay", dependencies: ["CutterFusion"]),
        .testTarget(name: "CutterFusionTests", dependencies: ["CutterFusion"]),
        // The haircut loop's logic (styles, where on the head, guard commands, gate, coverage).
        // Pure Swift, no ARKit or Bluetooth: used by the HairBarbot app.
        .target(name: "HaircutControl"),
        .testTarget(name: "HaircutControlTests", dependencies: ["HaircutControl"],
                    resources: [.copy("style_golden.json")]),
    ]
)
