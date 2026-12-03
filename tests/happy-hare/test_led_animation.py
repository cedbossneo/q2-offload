"""The Box LEDs must stay static: 'animation: False' in config/klipper/q2_box.cfg has to reach
Happy Hare as False. An animated effect sends the Box MCU a frame every 1/frame_rate s, each
scheduled 100 ms ahead, and a short stall of the network link then shuts it down ("Timer too
close"). Reads how the patched mmu_leds.py takes the option and evaluates it with Klipper's
config semantics. Usage: python3 tests/happy-hare/test_led_animation.py <happy-hare tree>"""
import ast
import configparser
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
BOX_CFG = ROOT / "config/klipper/q2_box.cfg"
SECTION = "mmu_leds unit0"


class KlipperConfig:
    """Like Klipper's ConfigWrapper: get() returns the raw text, getboolean() parses it."""

    def __init__(self, section):
        self.section = section

    def get(self, option, default=None):
        return self.section.get(option, default)

    def getboolean(self, option, default=None):
        if option not in self.section:
            return default
        return self.section.getboolean(option)


def animation_expression(tree):
    source = (pathlib.Path(tree) / "extras/mmu/unit/mmu_leds.py").read_text()
    for node in ast.walk(ast.parse(source)):
        if (isinstance(node, ast.Assign) and len(node.targets) == 1
                and ast.unparse(node.targets[0]) == "self.animation"):
            return ast.Expression(node.value)
    raise AssertionError("mmu_leds.py no longer sets self.animation")


def animation(tree, section):
    code = compile(animation_expression(tree), "mmu_leds.py", "eval")
    return eval(code, {"config": KlipperConfig(section)})


def run(tree):
    cfg = configparser.RawConfigParser(strict=False)
    cfg.read(BOX_CFG)
    box = cfg[SECTION]
    assert box.get("animation") == "False", "q2_box.cfg must keep the Box LEDs static"
    assert animation(tree, box) is False, "animation: False must be read as False"

    cfg[SECTION]["animation"] = "True"
    assert animation(tree, cfg[SECTION]) is True
    del cfg[SECTION]["animation"]
    assert animation(tree, cfg[SECTION]) is True, "Happy Hare's default is animated"


if __name__ == "__main__":
    run(sys.argv[1])
    print("LED animation tests passed")
