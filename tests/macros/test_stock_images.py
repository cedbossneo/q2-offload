"""Check the stock images built for going back to stock. Usage: python3 tests/macros/test_stock_images.py"""
import importlib.util
import io
import pathlib
import struct
import tarfile
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("stock_images", ROOT / "scripts/stock-images.py")
stock = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stock)

SP, RESET = 0x20005000, 0x0800B7C1


def qidi_image(sp=SP, reset=RESET, size=0x8000):
    """A stand-in for a Qidi image linked for 0x8008000: vector table, then filler."""
    return struct.pack("<II", sp, reset) + bytes(range(256)) * (size // 256 - 1) + b"\0" * 248


def words(blob, offset, count):
    return struct.unpack_from("<%dI" % count, blob, offset)


def test_mainboard_image_is_flashed_as_is():
    image = qidi_image()
    assert stock.build(image, "main") == image


def test_toolhead_and_box_start_with_a_trampoline_katapult_accepts():
    image = qidi_image()
    for board, start in (("thr", 0x8002000), ("box", 0x8004000)):
        blob = stock.build(image, board)
        sp, entry = words(blob, 0, 2)
        # Katapult boots only if the first word is neither 0 nor 0xffffffff, then jumps to word 1
        assert sp == SP
        assert entry == start + 8 + 1, hex(entry)
        assert blob[8:24] == stock.TRAMPOLINE_CODE
        assert words(blob, 24, 2) == (0x8008000, 0xE000ED08)
        # Qidi's image lands unchanged at 0x8008000, 0xff in between
        offset = 0x8008000 - start
        assert blob[offset:] == image
        assert set(blob[32:offset]) == {0xFF}


def test_trampoline_is_the_tested_code():
    # ldr r0,[pc,#12]; ldr r1,[pc,#16]; str r0,[r1]; ldr r1,[r0]; msr msp,r1; ldr r1,[r0,#4]; bx r1
    assert stock.TRAMPOLINE_CODE.hex() == "034804490860016881f308884168" + "0847"


def test_images_not_linked_for_0x8008000_are_refused():
    for bad in (qidi_image(sp=0xFFFFFFFF), qidi_image(reset=0x08002101), qidi_image(reset=0x0800B7C0), b"\0" * 4):
        try:
            stock.build(bad, "thr")
        except stock.ImageError:
            continue
        raise AssertionError("accepted a bad image")


def deb_with(path, data):
    tar_bytes = io.BytesIO()
    with tarfile.open(fileobj=tar_bytes, mode="w:xz") as tar:
        info = tarfile.TarInfo(path)
        info.size = len(data)
        tar.addfile(info, io.BytesIO(data))
    members = [("debian-binary", b"2.0\n"), ("control.tar.xz", b"x"), ("data.tar.xz", tar_bytes.getvalue())]
    out = b"!<arch>\n"
    for name, body in members:
        out += ("%-16s%-12s%-6s%-6s%-8s%-10d`\n" % (name, 0, 0, 0, 100644, len(body))).encode()
        out += body + (b"\n" if len(body) & 1 else b"")
    return out


def test_release_zip_gives_all_three_boards():
    main, thr, box = qidi_image(reset=0x0800E22D), qidi_image(), qidi_image(reset=0x0800CBE5)
    with tempfile.TemporaryDirectory() as tmp:
        zip_path = pathlib.Path(tmp) / "Q2_V1.1.1.zip"
        with zipfile.ZipFile(zip_path, "w") as archive:
            archive.writestr("QD_Q2_MCU", main)
            archive.writestr("QD_Q2_THR", thr)
            archive.writestr("QD_Q2_SOC_V1.1.1_20260109_Release", deb_with(stock.BOX_IN_PACKAGE, box))
        out = pathlib.Path(tmp) / "out"
        assert stock.main([str(zip_path), str(out)]) == 0
        assert (out / "main.bin").read_bytes() == main
        assert (out / "thr.bin").read_bytes()[0x6000:] == thr
        assert (out / "box.bin").read_bytes()[0x4000:] == box
        assert len((out / "SHA256SUMS").read_text().splitlines()) == 3


def test_a_zip_without_qidi_images_is_refused():
    with tempfile.TemporaryDirectory() as tmp:
        zip_path = pathlib.Path(tmp) / "other.zip"
        with zipfile.ZipFile(zip_path, "w") as archive:
            archive.writestr("readme.txt", "x")
        assert stock.main([str(zip_path), str(pathlib.Path(tmp) / "out")]) == 1


if __name__ == "__main__":
    tests = [f for name, f in sorted(globals().items()) if name.startswith("test_")]
    for test in tests:
        test()
    print("%d stock image tests passed" % len(tests))
