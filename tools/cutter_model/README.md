# Cutter model for BarBot's Cutter Track tab

`export_mesh.py` turns the cutter CAD assembly (STEP, exported from Onshape) into the simplified
model the app draws: `ios/BarBot/BarBot/CutterTrack/cutter.obj` + `cutter.mtl` (meters, cutter frame
= the assembly's origin). Boards, wires, screws and sensors are left out; the rest is reduced to
about 4,500 triangles.

```
pip install cadquery-ocp fast-simplification numpy
python3 export_mesh.py Complete_Hairbarbot_Cutter_CAD_Assembly.step ../../ios/BarBot/BarBot/CutterTrack/cutter.obj
```

If the tag plates or the guard move in the CAD, also update the numbers in
`ios/BarBot/BarBot/CutterTrack/CutterGeometry.swift` (tag centers, guard points).
