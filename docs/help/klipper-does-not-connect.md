---
title: Klipper does not connect
description: What reconnects Klipper on its own, and what to check when it doesn't.
---

**Usually, wait a minute.** When the printer was switched on after the host, the host
restarted, or the network dropped, `q2-link-watch` brings Klipper back on its own: once the
printer answers on the network, it restarts the links on both sides and Klipper, tries again a
minute later if needed, then every 10 minutes.

It never touches a heater or other fault: those need you to read the message. If the link was
lost during a print, that print has stopped; use power-loss recovery to resume it.

## If it doesn't come back

1. **See what runs on both sides:**

   ```sh
   cd ~/q2-offload && ./install.sh status
   ```

2. **Read what the watchdog saw** before each restart (connections, printer devices, kernel
   messages): `~/printer_data/logs/q2-link-watch.log`.

3. **Did the host's address change?** The printer only accepts the host address saved at
   install. Run `./install.sh printer` to save the new one.

4. **Check the links.** On the host, `journalctl -u 'q2-serial-bridge@*'` (they reconnect every
   second) and `~/printer_data/logs/klippy.log`. On the printer,
   `systemctl status 'q2-serial-proxy@*'`.

Still stuck? Open an [issue](https://github.com/cedbossneo/q2-offload/issues) with the output
of `./install.sh status` and the end of `q2-link-watch.log`.

## "Timer too close" or "Lost communication" during a print

Klipper sends the printer its moves a little ahead of time, and a network or host stall of a
few hundred milliseconds stops the print with "Timer too close". A network drop of a few
seconds stops it with "Lost communication with MCU": Klipper names the first board it misses,
often `THR`, but in `klippy.log` the `Stats` lines show every board stop answering at the same
second. That is the network between the host and the printer, not the toolhead. Use a network
cable, keep the host lightly loaded, and don't put the host on Wi-Fi.

To find what dropped, look at both sides at the time of the error, for the network interface
going down and up, or a DHCP renewal:

```sh
journalctl -k | grep -iE 'link (is )?(up|down)'      # on the host, then on the printer
journalctl -u NetworkManager | grep -i dhcp
```

`q2-link-watch.log` also records the host's last link messages before each restart.

### The printer has both a network cable and Wi-Fi

When the printer board is on the same network through its cable and its Wi-Fi, the router
can learn the Wi-Fi card for the cable's address: the links to the boards then come in over
Wi-Fi, with tens of milliseconds of jitter, and "Timer too close" comes back at every start.
The signs: `ping <printer>` from the host takes more than a millisecond or two, and the
`srtt` values in the `Stats` lines of `klippy.log` stay above `0.005`. On the printer, the
Wi-Fi receive counter climbs while you ping the cable's address:

```sh
cat /sys/class/net/wlan0/statistics/rx_packets   # twice, around a ping from the host
```

Updates since this fix make the printer answer for an address only on the interface that
owns it (`/etc/sysctl.d/90-q2-offload-arp.conf`); the router corrects itself within a few
minutes. On an older install, turn the printer's Wi-Fi off, or run on the printer
`sudo bash ~/q2-offload/q2-printer.sh arp-pin` after copying the new script there with
`./install.sh update`. Then `FIRMWARE_RESTART`.
