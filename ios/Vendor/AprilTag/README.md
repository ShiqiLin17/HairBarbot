# AprilTag (vendored) + cutter pose solver

Swift package used by BarBot's **Cutter Track** tab (`import AprilTagC`).

- `Sources/AprilTagC/` (except `cutter_pose.c` and `include/cutter_pose.h`): the
  [AprilTag 3](https://github.com/AprilRobotics/apriltag) C library, copied at commit `b7c0ebe`
  (BSD 2-clause, `LICENSE-apriltag.md`). Only tag36h11 is used.
- `cutter_pose.c`: finds the tags, then solves one cutter pose from all known tags in view
  (AprilTag's single-tag pose as a start, then Levenberg–Marquardt on all corners). Picks between
  the two answers a single face-on tag can have using the last good rotation.
- `Tests/`: synthetic-picture tests (renders the three tags for known cutter poses, checks the
  solved pose). Needs Python with OpenCV and a C compiler:

  ```
  cd Tests && python3 run_tests.py
  ```
  Result on 2026-12-06: all 8 cases pass; one tag ≤ 1.3° and ≤ 4 mm at the guard, two tags
  ≤ 0.4° and ≤ 1 mm.
