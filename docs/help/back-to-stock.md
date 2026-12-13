---
title: Going back to stock
description: Putting Qidi's firmware back through Katapult, without an ST-Link. Not automated yet.
---

> [!WARNING]
> This procedure was worked out and tested by
> [eldiablotin](https://github.com/cedbossneo/q2-offload/issues/51) on a Q2 + Qidi Box, and
> confirmed on a Q2 without a Box. It is still done by hand: the installer has no `uninstall`
> command yet. Read it all before starting, and ask in the
> [issues](https://github.com/cedbossneo/q2-offload/issues) if a step does not answer as shown.

**No ST-Link is needed to put Qidi's firmware back.** Qidi's three images are flashed through
Katapult, like q2-offload's Klipper. Katapult stays installed, so the printer can be converted
again later.

## The images

| Board | Qidi image | Katapult application start | Flashed as |
|---|---|---|---|
| Mainboard | `QD_Q2_MCU` | 0x8008000 (same as Qidi) | as is |
| Toolhead | `QD_Q2_THR` | 0x8002000 | trampoline + padding, Qidi's image at 0x8008000 |
| Qidi Box | `mcu_box_to_v2_1.1.3.bin` | 0x8004000 | trampoline + padding, Qidi's image at 0x8008000 |

**Padding alone does not boot on the toolhead and the Box.** Qidi's images are linked for
0x8008000, but Katapult starts the application at its own offset: it reads the stack pointer
and the reset address from the first two words there, and stays in the bootloader when the
first word is `0xffffffff`. The images therefore start with a 32-byte trampoline that Katapult
runs as the application: it points the vector table at 0x8008000, loads Qidi's stack pointer and
jumps to Qidi's reset handler. Trampoline by eldiablotin.

**Where the images come from:** Qidi's [`Q2_V1.1.1` release](https://github.com/QIDITECH/QIDI_Q2/releases/tag/Q2_V1.1.1)
(`Q2_V1.1.1.zip`). It holds `QD_Q2_MCU` and `QD_Q2_THR`, and the Box image is inside its system
package (`QD_Q2_SOC_…`, a `.deb`). q2-offload's backup (`~/q2-offload/backup-*.tgz` on the
printer) holds the configuration only: there is no `~/bck_firmware/`, and Qidi's updater deletes
`~/klipper.bin` and `~/klipper_THR.bin` once it has flashed them. Only the Box image may still be
in the printer's home (`/home/mks`, or `/home/qidi` from 01.01.02), byte-identical to the one in
the zip.

On the Klipper host, build the three files from the zip:

```sh
cd ~/q2-offload
curl -fLO https://github.com/QIDITECH/QIDI_Q2/releases/download/Q2_V1.1.1/Q2_V1.1.1.zip
python3 scripts/stock-images.py Q2_V1.1.1.zip ~/stock-images
```

It checks that each image is linked for 0x8008000 and writes `main.bin`, `thr.bin`, `box.bin`
and `SHA256SUMS`. Without a Box, ignore `box.bin`.

## Steps

**0. Back up** the host's `~/printer_data/config`, the Moonraker database and your G-code files.
No print running, hot end and bed cold, no cable touched while flashing.

**1. Stop everything that talks to the boards.** On the Klipper host:

```sh
sudo systemctl disable --now q2-link-watch klipper
sudo systemctl stop moonraker 'q2-serial-bridge@*'
```

On the printer (`ssh mks@<printer>`):

```sh
sudo systemctl disable --now helixscreen
sudo bash ~/q2-offload/q2-printer.sh proxies-stop
fuser /dev/ttyS4 /dev/ttyACM*      # must print nothing
```

**2. Copy the images** to the printer and check them there:

```sh
scp -r ~/stock-images mks@<printer>:     # on the host
cd ~/stock-images && sha256sum -c SHA256SUMS   # on the printer
```

**3. Flash one board at a time, mainboard first, toolhead last** (it has no USB, so it is the
hardest to recover). For each board: ask for the bootloader, **read the status and stop if the
application start or the MCU type is not the one shown**, flash, check it comes back.

```sh
PY=~/klippy-env/bin/python; FT=~/q2-offload/flashtool.py
# Mainboard
$PY $FT -d /dev/serial/by-id/usb-Klipper_stm32f407xx_*-if00 -r
$PY $FT -d /dev/serial/by-id/usb-katapult_stm32f407xx_*-if00 -s   # Application Start: 0x8008000, MCU type: stm32f407xx
$PY $FT -d /dev/serial/by-id/usb-katapult_stm32f407xx_*-if00 -f ~/stock-images/main.bin
ls /dev/serial/by-id/                                             # usb-Klipper_QIDI_MAIN_V2_…
# Qidi Box (skip without a Box)
$PY $FT -d /dev/serial/by-id/usb-Klipper_stm32f401xc_*-if00 -r
$PY $FT -d /dev/serial/by-id/usb-katapult_stm32f401xc_*-if00 -s   # Application Start: 0x8004000, MCU type: stm32f401xc
$PY $FT -d /dev/serial/by-id/usb-katapult_stm32f401xc_*-if00 -f ~/stock-images/box.bin
ls /dev/serial/by-id/                                             # usb-Klipper_QIDI_BOX_V2_…
# Toolhead
$PY $FT -d /dev/ttyS4 -b 500000 -r; sleep 1
$PY $FT -d /dev/ttyS4 -b 500000 -s                                # Application Start: 0x8002000, MCU type: stm32f103xe
$PY $FT -d /dev/ttyS4 -b 500000 -f ~/stock-images/thr.bin
```

Each write ends with `Verification Complete`. If a write is cut, Katapult is still there: ask
for the bootloader again and repeat it.

**4. Start Qidi's services again** on the printer:

```sh
sudo bash ~/q2-offload/q2-printer.sh stock-start
```

**5. Point Qidi's Klipper at the mainboard.** `printer_data/config/MCU_ID.cfg` (owned by root)
may still name the mainboard as q2-offload's Klipper did (`usb-Klipper_stm32f407xx_…`), and
Qidi's Klipper then says `Unable to open serial port`. Take it back from the backup made before
the conversion:

```sh
tar xzf ~/q2-offload/backup-<first>.tgz -O printer_data/config/MCU_ID.cfg > /tmp/MCU_ID.cfg
cat /tmp/MCU_ID.cfg                 # must name usb-Klipper_QIDI_MAIN_V2_…
sudo cp /tmp/MCU_ID.cfg ~/printer_data/config/MCU_ID.cfg
sudo systemctl restart klipper
```

`klippy.log` then lists `KLP_MCU_MAIN_V2_1.0.4`, `KLP_MCU_THR_V2_1.0.5` (and
`KLP_MCU_MKS_V2_1.1.3` for the Box): the toolhead answering is the proof its trampoline works.

**6. Give the screen back to Qidi's app.** HelixScreen keeps Qidi's screen app from starting
(drop-ins in `/etc/systemd/system/{makerbase-client,lightdm}.service.d/`). Its uninstaller
refuses to run from its own directory, so copy it out first:

```sh
cp ~/helixscreen/scripts/uninstall.sh /tmp/uninstall.sh
sudo sh /tmp/uninstall.sh           # asks for confirmation
sudo systemctl disable --now helixscreen-update.path
sudo rm -f /etc/systemd/system/helixscreen-update.path /etc/systemd/system/helixscreen-update.service
sudo systemctl daemon-reload
```

**7. Reboot the printer** and check: `klipper`, `moonraker`, `makerbase-client` and `lightdm`
active, Klipper ready with the three Qidi versions, the stock screen back.

## What stays changed

- **Qidi's bootloader is replaced by Katapult**, so Qidi's own MCU updates (which look for
  Qidi's bootloader) will probably not work. Putting Qidi's bootloader back needs an ST-Link
  (full-flash dumps of the mainboard and toolhead exist in
  [MisterSheikh/Qidi_Q2_Mainline_Klipper](https://github.com/MisterSheikh/Qidi_Q2_Mainline_Klipper),
  none for the Box); not provided.
- **The trampoline** is 32 bytes in front of Qidi's image, between Katapult and Qidi's firmware.
  Converting again with q2-offload overwrites it like any application.
- **On the Klipper host**, needrestart keeps skipping Klipper, Moonraker and the `q2-*`
  services after OS updates. To go back to its default:
  `sudo rm -f /etc/needrestart/conf.d/q2-offload.conf`.
