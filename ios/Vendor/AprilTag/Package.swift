// swift-tools-version:5.9
// AprilTag 3 (tag36h11 only) plus HairBarbot's cutter pose solver, for BarBot's Cutter Track tab.
// AprilTag source: https://github.com/AprilRobotics/apriltag (BSD 2-clause, see LICENSE-apriltag.md),
// copied at commit b7c0ebe. Only the files the detector and pose code need.
import PackageDescription

let package = Package(
    name: "AprilTag",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "AprilTagC", targets: ["AprilTagC"]),
    ],
    targets: [
        .target(
            name: "AprilTagC",
            path: "Sources/AprilTagC",
            cSettings: [
                .headerSearchPath("include/common"),
                .define("NDEBUG"),
                .unsafeFlags(["-O3", "-w"]),
            ]
        ),
    ]
)
