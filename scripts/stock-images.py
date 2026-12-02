#!/usr/bin/env python3
"""Build Qidi's stock MCU images for flashing through Katapult (going back to stock).

Qidi's three images are linked for 0x8008000. Katapult starts the application at its own
offset: 0x8008000 on the mainboard (image flashed as is), 0x8002000 on the toolhead and
0x8004000 on the Box. There, padding alone does not boot: Katapult reads the first word at its
offset as the stack pointer, finds 0xffffffff and stays in the bootloader. So the toolhead and
Box images start with a 32-byte trampoline that Katapult runs as the application: it points
VTOR at 0x8008000, loads Qidi's stack pointer and jumps to Qidi's reset handler.
Trampoline and analysis by eldiablotin, tested on a Q2 + Box (issue #51).

Usage:
  stock-images.py Q2_V1.1.1.zip OUTDIR            (mainboard, toolhead and Box from Qidi's zip)
  stock-images.py --main QD_Q2_MCU --thr QD_Q2_THR --box mcu_box_to_v2_1.1.3.bin OUTDIR
Writes main.bin, thr.bin, box.bin (what was given) and SHA256SUMS. Standard library only.
"""
import argparse
import hashlib
import io
import pathlib
import struct
import sys
import tarfile
import zipfile

QIDI_LINK_ADDRESS = 0x8008000
# Katapult application start per board (printer/q2-printer.sh OFFSET)
KATAPULT_START = {"main": 0x8008000, "thr": 0x8002000, "box": 0x8004000}
RAM_START, RAM_END = 0x20000000, 0x20020000
SCB_VTOR = 0xE000ED08
TRAMPOLINE_SIZE = 0x20
# Thumb code at launch address + 8, followed by two literals (TARGET, SCB_VTOR):
#   ldr r0, =TARGET ; ldr r1, =SCB_VTOR ; str r0, [r1]    (VTOR = Qidi's vector table)
#   ldr r1, [r0]    ; msr msp, r1                         (Qidi's initial stack pointer)
#   ldr r1, [r0, #4]; bx r1                               (Qidi's reset handler)
TRAMPOLINE_CODE = struct.pack("<8H", 0x4803, 0x4904, 0x6008, 0x6801, 0xF381, 0x8808, 0x6841, 0x4708)
# Where Qidi's 1.1.1 package (the .deb in the release zip) installs the Box image
BOX_IN_PACKAGE = "./home/mks/mcu_box_to_v2_1.1.3.bin"
ZIP_NAMES = {"main": "QD_Q2_MCU", "thr": "QD_Q2_THR"}


class ImageError(Exception):
    pass


def check_vectors(image, name):
    """Qidi's stack pointer and reset handler: refuse anything not linked for 0x8008000."""
    if len(image) < 8:
        raise ImageError("%s: too short to be an MCU image" % name)
    sp, reset = struct.unpack("<II", image[:8])
    if not RAM_START < sp <= RAM_END:
        raise ImageError("%s: initial stack pointer 0x%08x is not in RAM" % (name, sp))
    if not (reset & 1 and QIDI_LINK_ADDRESS < reset < QIDI_LINK_ADDRESS + len(image)):
        raise ImageError("%s: reset handler 0x%08x is not a Thumb address inside an image linked for 0x%x"
                         % (name, reset, QIDI_LINK_ADDRESS))
    return sp


def trampoline(sp, launch_address):
    """The 32 bytes Katapult starts: a vector table (SP, reset = the code right after it) + code."""
    code_entry = launch_address + 8 + 1  # Thumb
    blob = struct.pack("<II", sp, code_entry) + TRAMPOLINE_CODE + struct.pack("<II", QIDI_LINK_ADDRESS, SCB_VTOR)
    assert len(blob) == TRAMPOLINE_SIZE
    return blob


def build(image, board):
    """The bytes to flash at Katapult's start for this board, with Qidi's image at 0x8008000."""
    sp = check_vectors(image, board)
    start = KATAPULT_START[board]
    if start == QIDI_LINK_ADDRESS:
        return image
    head = trampoline(sp, start)
    return head + b"\xff" * (QIDI_LINK_ADDRESS - start - len(head)) + image


def box_from_package(package):
    """Qidi's Box image from the qidi-q2-system .deb (an ar archive holding data.tar.xz)."""
    if not package.startswith(b"!<arch>\n"):
        raise ImageError("the system package in the zip is not a .deb")
    pos = 8
    while pos + 60 <= len(package):
        header = package[pos:pos + 60]
        name = header[:16].decode("ascii", "replace").strip().rstrip("/")
        size = int(header[48:58].decode("ascii").strip())
        body = package[pos + 60:pos + 60 + size]
        if name.startswith("data.tar"):
            with tarfile.open(fileobj=io.BytesIO(body)) as tar:
                try:
                    member = tar.extractfile(BOX_IN_PACKAGE)
                except KeyError:
                    member = None
                if member is None:
                    raise ImageError("no %s in Qidi's system package" % BOX_IN_PACKAGE)
                return member.read()
        pos += 60 + size + (size & 1)
    raise ImageError("no data.tar in Qidi's system package")


def images_from_zip(path):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        found = {board: archive.read(name) for board, name in ZIP_NAMES.items() if name in names}
        packages = [n for n in names if n.startswith("QD_Q2_SOC_")]
        if packages:
            found["box"] = box_from_package(archive.read(packages[0]))
    missing = [ZIP_NAMES[b] for b in ZIP_NAMES if b not in found]
    if missing:
        raise ImageError("%s has no %s: is it Qidi's Q2 release zip?" % (path, ", ".join(missing)))
    return found


def write_images(images, outdir):
    outdir.mkdir(parents=True, exist_ok=True)
    sums = []
    for board in ("main", "thr", "box"):
        if board not in images:
            continue
        blob = build(images[board], board)
        (outdir / ("%s.bin" % board)).write_bytes(blob)
        digest = hashlib.sha256(blob).hexdigest()
        sums.append("%s  %s.bin\n" % (digest, board))
        print("%s.bin  %6d bytes  flash at 0x%x%s" % (board, len(blob), KATAPULT_START[board],
              "" if KATAPULT_START[board] == QIDI_LINK_ADDRESS else " (trampoline to 0x%x)" % QIDI_LINK_ADDRESS))
    (outdir / "SHA256SUMS").write_text("".join(sums))


def main(argv=None):
    parser = argparse.ArgumentParser(description="Build Qidi's stock MCU images for Katapult")
    parser.add_argument("source", nargs="?", help="Qidi's release zip (Q2_V1.1.1.zip)")
    parser.add_argument("outdir", help="where to write the images")
    for board, name in (("main", "QD_Q2_MCU"), ("thr", "QD_Q2_THR"), ("box", "mcu_box_to_v2_1.1.3.bin")):
        parser.add_argument("--" + board, type=pathlib.Path, help="%s, instead of the zip's" % name)
    args = parser.parse_args(argv)
    try:
        images = images_from_zip(args.source) if args.source else {}
        for board in KATAPULT_START:
            path = getattr(args, board)
            if path:
                images[board] = path.read_bytes()
        if not images:
            parser.error("give Qidi's release zip or at least one of --main, --thr, --box")
        write_images(images, pathlib.Path(args.outdir))
    except (ImageError, OSError, zipfile.BadZipFile, tarfile.TarError) as error:
        print("ERROR: %s" % error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
