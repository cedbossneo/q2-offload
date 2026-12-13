---
title: Updates
description: Update from Mainsail or Fluidd in one click; what happens, and when the boards need flashing.
---

## Update from Mainsail or Fluidd

Open the update manager and update **q2-offload**. It installs the new Klipper, Happy Hare,
autopa, web interfaces and failure detection, moves HelixScreen on the touchscreen to the
version tested with them (never back to an older one you took from its own **Settings >
Updates**), then restarts Klipper. Progress shows in the console.

- **Never during a print.** If one is running, a dialog says how to apply the update afterwards.
- **The boards are never flashed from there**, because flashing needs someone at the
  printer. If the new Klipper needs them flashed, everything else is updated, Klipper stays
  on the version of the boards, and a dialog gives the command to run later.

Your own changes are kept: see [what is yours](#what-is-yours).

## When the boards need flashing

The host and the boards must run the same Klipper. When an update needs them flashed, run
this on the host, next to the printer:

```sh
cd ~/q2-offload && ./install.sh flash
```

It checks each board before writing and asks you to type `FLASH`. Until then, Klipper stays on
the version the boards have.

## System updates

The host's automatic security updates (unattended-upgrades) stay on. On Ubuntu Server they
are followed by needrestart, which restarts the services using an updated library: that ended
prints. The installer tells needrestart to leave Klipper, Moonraker and the `q2-*` services
alone (`/etc/needrestart/conf.d/q2-offload.conf`). They keep running on the old library until
their next restart: restart Klipper, or reboot the host, after a print.

- The operating system packages are also listed in the update manager of Mainsail and
  Fluidd, which, like every update from there, refuses to run during a print.
- Automatic reboots after updates are off by default on Debian and Ubuntu. If you turned them
  on (`Unattended-Upgrade::Automatic-Reboot`), a reboot during a print ends it.

## Stable or latest

The installer asked which versions to offer:

| Channel | Offers |
|---|---|
| `stable` (default) | versions tested on a printer by the maintainer |
| `latest` | every version that passes the automatic tests |

Change it with `./install.sh host --channel stable` or `--channel latest`.

Every day, the automatic tests move Klipper, Happy Hare, Moonraker, autopa, the web
interfaces, HelixScreen and the other components to their latest versions, re-apply q2-offload's patches, build the firmware,
install everything on a clean machine and check the configuration. Only a version that passes
is offered.

## What is yours

- Your edits to the installed config files are kept, and so are files copied there by hand.
  When q2-offload changes one of them, the new version is written next to yours as `*.new`,
  and the end of the update lists them: in the dialog in Mainsail or Fluidd, and in the
  terminal. Compare each with its `.new`; to take the new versions, when no print is running,
  run `cd ~/q2-offload && ./install.sh use-new` on the host. It keeps yours as `.bak-<date>`
  and restarts Klipper. `printer.cfg` is never replaced: its `.new` is only for comparison.
- `printer.cfg` and `moonraker.conf` are yours after the first install: updates don't change
  them. When a version brings something worth adding there, the
  [older installs](../reference/older-installs.md) page says what.
- Settings listed in `config/happy-hare/overrides.cfg` are applied again at every update.

<details>
<summary>Update from a terminal</summary>

```sh
cd ~/q2-offload && ./install.sh update
```

It applies the version checked out in `~/q2-offload` (the one Moonraker installed; `git pull`
first to take the head of `main`). When the Klipper version changes it asks whether to flash
the boards now. Its log is `~/printer_data/logs/q2-offload-update.log`.

</details>

> [!WARNING]
> Klipper, Happy Hare and autopa are not listed on their own in the update manager: they are
> patched, and the firmware must match Klipper. Klipper shows as "dirty" or "invalid" there.
> Never use **Recover** on it.
