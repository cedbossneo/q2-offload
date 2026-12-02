"""Check when the link watchdog steps in. Usage: python3 tests/macros/test_link_watch.py"""
import importlib.util
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("watch", ROOT / "host/q2-link-watch.py")
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)


def act(state, message="", printer_up=True, seconds=0):
    return watch.should_restart(state, message, printer_up, seconds)


def test_connection_error_restarts_the_links():
    assert act("error", "mcu 'mcu': Unable to connect")
    # issue #51: the first restart must already free the printer's side
    assert act("shutdown", "Lost communication with MCU 'THR'")
    assert act("error", "mcu 'THR': Timeout on connect")


def test_faults_a_person_must_see_are_left_alone():
    for message in ("Heater extruder not heating at expected rate", "MCU 'mcu' shutdown: ADC out of range",
                    "Option 'x' is not valid in section 'y'", ""):
        assert not act("shutdown", message) and not act("error", message)


def test_nothing_while_the_printer_is_off():
    assert not act("error", "mcu 'mcu': Unable to connect", printer_up=False)


def test_startup_gets_time_to_connect():
    assert not act("startup", seconds=30)
    assert act("startup", seconds=watch.STARTUP_GRACE_SECONDS)


def test_a_working_printer_is_left_alone():
    assert not act("ready", seconds=9999)


if __name__ == "__main__":
    tests = [f for name, f in sorted(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
    print("%d link watch tests passed" % len(tests))
