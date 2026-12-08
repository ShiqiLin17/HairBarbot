# HairBarbot D2.2 guard: final assembly package (Dec 7, 2026)

Full assembly guide (parts, steps, wiring, firmware, checks): the shared doc
"HairBarbot D2.2 guard: final assembly guide".

## Contents
- `FINAL_assembly_overview.png`: the assembled guard on the Flowbee (scalp side and back-left).
- `HairBarbot_D22_final_assembly_half_inch.step` / `..._one_and_three_quarter_inch.step`: full colored CAD
  assembly at the shortest (1/2") and longest (1 3/4") guard length. Clash-checked: no clashes at either.
- `print/`: every printed part, STL + STEP, already oriented for printing. PLA, 4 walls.
  - Base D2.2: `D22_guard_long_with_nut_trap_and_fsr_pockets`, `D22_foot_long_rails`, `D22_bridge_mount`,
    `D22_motor_cap`, `fsr_puck_print_x2` (print 2).
  - Force pads: `ADDON_top_pad_plug`, `ADDON_bottom_pad_bar` (100% infill).
  - Duct: `3_duct_sleeve_S1_v2_lips_top_bottom`, `3_duct_sleeve_S2_v2_lips_top_bottom` (lips on top and bottom
    only; stand on the open end, 0.12 mm layers, no brim).
  - MCU mount: `2_MCU_mount_complete_with_vertical_imu` (one piece), OR the older `ADDON_maker_esp32_tray` plus
    `1_ADDON_imu_vertical_bracket`. Plus `ADDON_tray_left_bracket` and `ADDON_tray_spacer_x2` (print 2).
  - Tag plates, print LAST: `TAG_plate_side_CSK_print_x2` (print 2), `TAG_plate_rear_D22_CSK`
    (countersunk M3 flat-head screws: 8 mm side, 6 mm rear).
- `firmware/HairBarbot_guard/`: PlatformIO project for the Maker-ESP32 (hardware 4x encoder counting,
  1178 counts/mm, Hall zeroing, BNO055 on I2C, MOVE command) and the Python tools:
  `hairbarbot_serial.py` (lengths, calibration, IMU), `displacement_test.py` (motor accuracy),
  `extend_max.py` (go to the longest length).

Wiring: schematic BarBotSchematicV4 (see the guide's Wiring table).
