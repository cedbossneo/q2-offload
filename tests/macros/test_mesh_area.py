"""PRINT_START's bed mesh (config/klipper/gcode_macro_mmu.cfg): the area covers the slicer's first
layer (prime tower, skirt, brim) and the objects, Klipper's adaptive mesh without those bounds,
and _CHECK_PROBED_MESH warns when the probed mesh looks like something is on the bed.
Usage: python3 tests/macros/test_mesh_area.py"""
import configparser
import json
import math
import pathlib
import re

import jinja2

ROOT = pathlib.Path(__file__).resolve().parents[2]
CFG = ROOT / "config/klipper/gcode_macro_mmu.cfg"
PURGE = ROOT / "config/klipper/q2_purge.cfg"
MACHINE = ROOT / "slicer/orca/machine/Q2 Offload 0.4 nozzle.json"
MESH_CFG = {"mesh_min": [10.0, 10.0], "mesh_max": [260.0, 260.0], "probe_count": [6, 6]}
PARAMS = {"BED": "60", "HOTEND": "210", "CHAMBER": "0", "INITIAL_TOOL": "0", "REFERENCED_TOOLS": "0,1,2",
          "TOOL_MATERIALS": "PLA,PLA,PLA"}
# A 3-colour print with a prime tower behind the part (Orca's first_layer_print_min/max)
PART = [[52.45, 76.35], [217.55, 76.35], [217.55, 194.15], [52.45, 194.15]]
FIRST_LAYER = {"FIRST_LAYER_MIN": "51.85,75.75", "FIRST_LAYER_MAX": "217.65,254.722"}
ADAPTIVE = "BED_MESH_CALIBRATE ADAPTIVE=1 ADAPTIVE_MARGIN=10"


def section(path, name):
    cfg = configparser.RawConfigParser(strict=False)
    cfg.read(path)
    return cfg[name]


def env():
    return jinja2.Environment("{%", "%}", "{", "}", extensions=["jinja2.ext.do"])


def lines_of(text):
    lines = (line.split(";")[0].split("#")[0].strip() for line in text.splitlines())
    return [line for line in lines if line]


def print_start(objects=(PART,), mesh_cfg=MESH_CFG, **params):
    settings = {"printer": {"max_accel": 7000.0}}
    if mesh_cfg is not None:
        settings["bed_mesh"] = mesh_cfg
    printer = {"configfile": {"settings": settings}, "bed_mesh": {"profile_name": "", "profiles": {}},
               "exclude_object": {"objects": [{"name": "part%d" % i, "polygon": p} for i, p in enumerate(objects)]}}
    gcode = section(CFG, "gcode_macro PRINT_START")["gcode"]
    return lines_of(env().from_string(gcode).render(printer=printer, params={**PARAMS, **params}))


def calibrate(lines):
    found = [line for line in lines if line.startswith("BED_MESH_CALIBRATE")]
    assert len(found) == 1, found
    return found[0]


def area(line):
    values = dict(re.findall(r"(\w+)=(\S+)", line))
    pair = lambda key, kind: [kind(v) for v in values[key].split(",")]
    return pair("MESH_MIN", float), pair("MESH_MAX", float), pair("PROBE_COUNT", int), values.get("PROFILE")


def test_mesh_covers_the_prime_tower_and_the_part():
    low, high, counts, profile = area(calibrate(print_start(**FIRST_LAYER)))
    assert low == [41.85, 65.75]
    # The tower ends at Y254.7: margin clamped to the configured mesh area
    assert high == [227.65, 260.0]
    assert counts == [math.ceil(6 * (227.65 - 41.85) / 250), math.ceil(6 * (260 - 65.75) / 250)] == [5, 5]
    # Not "default": BED_MESH_CALIBRATE without ADAPTIVE would overwrite that profile
    assert profile == "ADAPTIVE"


def test_objects_outside_the_first_layer_still_count():
    # An object that starts above the first layer, beside it
    lines = print_start(objects=[PART[:], [[230.0, 20.0], [240.0, 20.0], [240.0, 30.0]]], **FIRST_LAYER)
    low, high, _, _ = area(calibrate(lines))
    assert low == [41.85, 10.0] and high == [250.0, 260.0]


def test_without_slicer_bounds_klipper_adaptive_mesh():
    # HelixScreen reprint of an older file, another slicer, or an older printer preset
    assert calibrate(print_start()) == ADAPTIVE


def test_unusable_bounds_fall_back_to_the_adaptive_mesh():
    assert calibrate(print_start(FIRST_LAYER_MIN="51.85", FIRST_LAYER_MAX="217.65,254.7")) == ADAPTIVE
    # Klipper without a [bed_mesh] section in the settings
    assert calibrate(print_start(mesh_cfg=None, **FIRST_LAYER)) == ADAPTIVE
    # Entirely outside the configured mesh area
    assert calibrate(print_start(objects=[], FIRST_LAYER_MIN="280,280", FIRST_LAYER_MAX="290,290")) == ADAPTIVE


def test_small_part_keeps_three_points_per_axis():
    _, _, counts, _ = area(calibrate(print_start(objects=[], FIRST_LAYER_MIN="130,130", FIRST_LAYER_MAX="140,140")))
    assert counts == [3, 3]


def test_purge_lines_are_inside_the_mesh():
    low, high, _, _ = area(calibrate(print_start(**FIRST_LAYER)))
    gcode = section(PURGE, "gcode_macro _BOX_PURGE_LINES")
    variables = {k[len("variable_"):]: float(v) for k, v in gcode.items() if k.startswith("variable_")}
    (min_x, min_y), (max_x, max_y) = (FIRST_LAYER[k].split(",") for k in ("FIRST_LAYER_MIN", "FIRST_LAYER_MAX"))
    bounds = {"MIN_X": min_x, "MIN_Y": min_y, "MAX_X": max_x, "MAX_Y": max_y}
    out = env().from_string(gcode["gcode"]).render(
        printer={"exclude_object": {"objects": []}}, params={"FLOW": "10", "HEIGHT": "0.2", **bounds}, **variables)
    moves = re.findall(r"G[01] X([\d.]+) Y([\d.]+)", out)
    assert moves
    for x, y in moves:
        assert low[0] <= float(x) <= high[0] and low[1] <= float(y) <= high[1], (x, y)


def test_orca_start_gcode_sends_the_first_layer_bounds():
    start = json.loads(MACHINE.read_text())["machine_start_gcode"]
    line = next(line for line in start.splitlines() if line.startswith("PRINT_START "))
    assert "FIRST_LAYER_MIN={first_layer_print_min[0]},{first_layer_print_min[1]}" in line
    assert "FIRST_LAYER_MAX={first_layer_print_max[0]},{first_layer_print_max[1]}" in line


def test_the_mesh_is_checked_after_probing_only():
    lines = print_start(**FIRST_LAYER)
    assert lines.index("BED_MESH_PROFILE SAVE=ADAPTIVE") < lines.index("_CHECK_PROBED_MESH")
    reuse = env().from_string(section(CFG, "gcode_macro PRINT_START")["gcode"]).render(
        printer={"configfile": {"settings": {"printer": {"max_accel": 7000.0}}},
                 "bed_mesh": {"profile_name": "default", "profiles": {"default": {}}}},
        params={**PARAMS, "SKIP_BED_MESH": "1"})
    assert "_CHECK_PROBED_MESH" not in lines_of(reuse)


def check(matrix):
    gcode = section(CFG, "gcode_macro _CHECK_PROBED_MESH")
    variables = {k[len("variable_"):]: float(v) for k, v in gcode.items() if k.startswith("variable_")}
    out = env().from_string(gcode["gcode"]).render(printer={"bed_mesh": {"probed_matrix": matrix}}, **variables)
    return [line for line in lines_of(out) if line.startswith("RESPOND")]


# Probed on a Q2 on 2026-12-02 (klippy.log): a bump at X181 Y158-204, then a leftover first layer
BUMP = [[-0.010294, 0.021855, 0.038559, 0.044705, 0.003017],
        [0.010909, 0.014994, 0.037427, 0.018677, -0.003278],
        [0.020449, 0.031670, 0.022701, 0.193873, 0.102785],
        [0.072199, 0.050430, 0.045245, 0.206577, 0.087906]]
LEFTOVER = [[0.246220, 0.204313, 0.234701, 0.226014, 0.181673],
            [0.173222, 0.218153, 0.234962, 0.221326, 0.185969],
            [0.186759, 0.223699, 0.223190, 0.363548, 0.281181],
            [0.216399, 0.236693, 0.223728, 0.398568, 0.260307]]
# The same bed without the bump
CLEAN = [[-0.010294, 0.021855, 0.038559, 0.044705, 0.003017],
         [0.010909, 0.014994, 0.037427, 0.018677, -0.003278],
         [0.020449, 0.031670, 0.022701, 0.031670, 0.020449],
         [0.072199, 0.050430, 0.045245, 0.050430, 0.020449]]


def test_a_bump_on_the_bed_warns_on_every_interface():
    responses = check(BUMP)
    assert len(responses) == 2
    assert responses[0].startswith('RESPOND TYPE=error MSG="Bed mesh: 0.22 mm between')
    assert responses[1].startswith('RESPOND TYPE=command MSG="action:notify Bed mesh: 0.22 mm')
    assert all("Something on the bed?" in r for r in responses)


def test_a_leftover_layer_warns_by_its_average():
    responses = check(LEFTOVER)
    assert responses and "+0.24 mm on average" in responses[0]


def test_a_flat_bed_or_no_mesh_says_nothing():
    assert check(CLEAN) == []
    assert check([[]]) == []
    # Lower than the Z tilt reference on average also counts
    assert check([[-0.12, -0.11], [-0.12, -0.11]])


if __name__ == "__main__":
    tests = [f for name, f in sorted(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
    print("%d mesh area tests passed" % len(tests))
