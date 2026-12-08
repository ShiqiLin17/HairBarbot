# Cutter model for BarBot's Cutter Track tab

`export_mesh.py` turns the cutter CAD assembly (STEP, exported from Onshape) into the simplified
model the app draws: `ios/BarBot/BarBot/CutterTrack/cutter.obj` + `cutter.mtl` (meters, cutter frame
= the assembly's origin). Boards, wires, screws and sensors are left out; the rest is reduced to
about 5,800 triangles.

The parts that slide out with the guard (`guard_long_with_nut_and_fsr`, `fsr_pucks`, `bottom_pad_bar`,
`top_pad_plug`) go to a separate `cutter_guard.obj` (ModelIO merges every object of one OBJ into one mesh,
so they couldn't be moved otherwise). In the CAD the guard is at **home, 1/2" (12.7 mm)**; the app slides it
along −Y (the lead screw axis) to the length the cutter reports (`CutterGeometry.guardOffset`).

```
pip install cadquery-ocp fast-simplification numpy    # Python 3.11 (no cadquery-ocp wheels for 3.15 yet)
python3 export_mesh.py Complete_Hairbarbot_Cutter_CAD_Assembly.step ../../ios/BarBot/BarBot/CutterTrack/cutter.obj
```

If the guard's home position changes in the CAD, update `CutterGeometry.cadGuardMm`. If the tag plates or the guard move in the CAD, also update the numbers in
`ios/BarBot/BarBot/CutterTrack/CutterGeometry.swift` (tag centers, guard points).
