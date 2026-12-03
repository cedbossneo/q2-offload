---
title: Bed mesh
description: How PRINT_START probes the bed, and the measurements behind its settings.
---

`PRINT_START` (`config/klipper/gcode_macro_mmu.cfg`) probes a mesh before every print. The steps:

1. **Home Z** with the load cell, at the centre of the bed.
2. **Heat the bed**.
3. **Run `Z_TILT_ADJUST`**: it probes X10 and X260 at Y137, levels the gantry and sets Z 0 there,
   on the hot bed.
4. **Probe the mesh** relative to that Z 0.

Qidi's stock firmware also re-homes Z on the hot bed before its mesh, so the reference is
taken at the same point in the sequence.

## Settings

- **Area**: the slicer's first layer (parts, prime tower, skirt, brim) plus the objects, with
  a 10 mm margin. Without the slicer's bounds, Klipper's adaptive mesh over the objects
  ([Slicer and G-code](slicer-gcode.md#start-g-code)).
- **Density**: a point at least every 30 mm, and at least 4 per axis. For example:

  | Area | Points | Time |
  |---|---|---|
  | 185 × 138 mm part | 8 × 6 | about 4.5 minutes |
  | Full plate | 10 × 10 | about 9.5 minutes |

  Each point takes about 5.7 s (two touches of the load cell).
- **Interpolation**: bicubic, tension 0.2 (`[bed_mesh]` in `printer.cfg`, and `ALGORITHM=bicubic`
  in `PRINT_START` for configs written before the change).
- **Warning** (`_CHECK_PROBED_MESH`): the print goes on, but Fluidd/Mainsail show an error and
  the touchscreen a notification when the mesh spans more than 0.25 mm or its average is more
  than 0.1 mm off the Z tilt reference.

## Measurements

The settings come from one Q2 bed, at 60 °C after a 10-minute soak, with a cold nozzle. The
reference was the average of two full-bed meshes of 11 × 11 points, 25 mm apart. Each candidate
mesh was then compared with that reference, using Klipper's own mesh code.

- **Repeatability**: the two reference meshes differ by 0.007 mm per point (standard deviation;
  at most 0.05 mm). On top of that, the whole bed moved 0.03 mm between the two passes, 11
  minutes apart.
- **The bed**: 0.15 mm from lowest to highest point over its whole surface, apart from two
  raised zones. One of them was a bump of 0.33 mm at X210 Y185, about 50 to 75 mm wide; the
  other, about 0.18 mm, was in a back corner.

Errors of each mesh against the reference, over a 185 × 138 mm part area that holds the bump.
The clean zone is the 108 mm of that area away from the bump. In the first two rows the mesh
was actually probed; the others were computed from the reference.

| Mesh | Points | Time | Max error | RMS | Max error, clean zone |
|---|---|---|---|---|---|
| Lagrange, 46 mm apart (the old setting), probed | 5 × 4 | 2 min | 0.138 mm | 0.043 mm | |
| Bicubic, 30 mm apart, probed | 8 × 6 | 4.6 min | 0.065 mm | 0.024 mm | |
| Lagrange, 46 mm apart | 5 × 4 | 2 min | 0.100 mm | 0.030 mm | 0.066 mm |
| Bicubic, 30 mm apart | 8 × 6 | 4.6 min | 0.104 mm | 0.018 mm | 0.031 mm |
| Bicubic, 25 mm apart | 9 × 7 | 6 min | 0.076 mm | 0.009 mm | 0.007 mm |
| Bicubic, 20 mm apart | 11 × 8 | 8.4 min | 0.040 mm | 0.007 mm | 0.011 mm |

What this shows:

- **The old mesh saw only part of the bump.** It measured a range of 0.23 mm where the bump
  rises 0.33 mm.
- **Lagrange oscillates.** On meshes probed on December 2 it lifted the nozzle up to 0.22 mm
  above the probed points, away from the bump.
- **Bicubic stays local.** Each segment only depends on its four neighbouring points.
- **Below 30 mm, the gain is small for the time it costs.** The bicubic tension barely matters:
  from 0 to 0.5 the max error moves from 0.111 to 0.094 mm.
- **The 0.25 mm warning leaves room for a normal bed.** The clean bed spans 0.15 mm, and the
  30 mm mesh measures the bump at 0.38 mm.

## When the warning shows

A bump or a step in the mesh is nearly always the sheet, not the printer:

- **Something under the magnetic sheet**: a piece of filament, part of a failed first layer.
  Clean under the sheet and the base, then put the sheet back on its pins.
- **A warped sheet**: check it on a flat surface.
- **Residue on top of the sheet.**

The mesh compensates for what it measures, but a sheet that moves or springs under the nozzle
does not hold a first layer well.
