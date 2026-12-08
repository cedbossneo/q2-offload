#!/usr/bin/env bash
# Simulated flash of a stock printer and of an already converted one, with fake serial
# devices and a fake flashtool.py (tests/flash-sim/flashtool.py). Runs as root in a
# throwaway Debian container: it creates /dev/serial/by-id entries and a user "mks".
# Usage: tests/flash-sim/run.sh <repo> <firmware-dir>
set -euo pipefail
REPO="${1:?repo}"; FW="${2:?firmware dir}"
command -v fuser >/dev/null || { apt-get update -qq >/dev/null; apt-get install -y -qq --no-install-recommends python3 psmisc sudo >/dev/null; }
useradd -m mks; W=/home/mks/q2-offload; mkdir -p $W/firmware $W/deployer /dev/serial/by-id
cp "$REPO/printer/q2-printer.sh" $W/; cp "$REPO/tests/flash-sim/flashtool.py" $W/flashtool.py
for m in main thr box; do mkdir -p $W/firmware/$m; cp "$FW/q2-$m.bin" $W/firmware/$m/klipper.bin; cp "$FW/q2-$m.dict" $W/firmware/$m/klipper.dict; done
for f in mcu thr mmu; do echo x > $W/deployer/$f-deployer.bin; done
# Stock flash: the reset moves a stock device to its bootloader name, hid-flash to Katapult
cp "$REPO/tests/flash-sim/q2_stock_reset.py" $W/q2_stock_reset.py
install -m 755 "$REPO/tests/flash-sim/hid-flash" /home/mks/hid-flash
rm -f /dev/ttyS4; touch /dev/ttyS4
echo "== scenario 1: first conversion (stock), deploy + flash"
touch /dev/serial/by-id/usb-Klipper_stm32f407xx_X-if00 /dev/serial/by-id/usb-Klipper_QIDI_BOX_V2_Y-if00 /tmp/thr-stock
bash $W/q2-printer.sh stock-check
mv /home/mks/hid-flash /home/mks/hid-flash.off
if bash $W/q2-printer.sh stock-check; then echo "FAIL: stock-check passed without hid-flash"; exit 1; fi
if bash $W/q2-printer.sh deploy-katapult main $W/deployer/mcu-deployer.bin; then echo "FAIL: deployed without hid-flash"; exit 1; fi
[ -e /dev/serial/by-id/usb-Klipper_stm32f407xx_X-if00 ] || { echo "FAIL: MCU touched without hid-flash"; exit 1; }
# Newer stock firmware has none: the conversion uses the copy the installer brings
mv /home/mks/hid-flash.off $W/hid-flash
out="$(bash $W/q2-printer.sh stock-check)"; echo "$out"
echo "$out" | grep -q "hid-flash: $W/hid-flash" || { echo "FAIL: the copy in the work directory is not used"; exit 1; }
bash $W/q2-printer.sh convert TESTID deploy
ls /dev/serial/by-id; [ "$(cat $W/firmware-id)" = TESTID ]
echo "== scenario 2: update (already Klipper + Katapult), re-run deploy is skipped"
out="$(bash $W/q2-printer.sh convert TESTID2 deploy)"; echo "$out"
[ "$(echo "$out" | grep -c "skipping the deployer")" = 3 ] || { echo "FAIL: deployer re-run on a converted MCU"; exit 1; }
echo "== scenario 3: swapped image is refused"
cp $W/firmware/box/klipper.dict $W/firmware/main/klipper.dict
if bash $W/q2-printer.sh flash main $W/firmware; then echo "FAIL: flashed a box image on the mainboard"; exit 1; fi
echo "refused as expected"
echo "== sudoers rule"
bash $W/q2-printer.sh sudoers
cat /etc/sudoers.d/q2-offload
su mks -c "sudo -n /bin/bash $W/q2-printer.sh detect" >/dev/null || { echo "FAIL: passwordless rule does not match"; exit 1; }
if su mks -c "sudo -n /bin/true" 2>/dev/null; then echo "FAIL: rule is too broad"; exit 1; fi
echo "== scenario 4: stock firmware 01.01.02+ layout, /home/mks is a symlink to /home/qidi"
useradd -m qidi; cp -a /home/mks/. /home/qidi/; rm -rf /home/mks; ln -s /home/qidi /home/mks
chown -R qidi: /home/qidi
out="$(SUDO_USER=mks bash /home/qidi/q2-offload/q2-printer.sh stock-check)"; echo "$out"
[ "$(echo "$out" | grep -c "home: /home/qidi")" = 1 ] || { echo "FAIL: the symlink was not resolved"; exit 1; }
[ "$(stat -c %U /home/qidi/q2-offload)" = mks ] || { echo "FAIL: work directory not left to the login"; exit 1; }
SUDO_USER=mks bash /home/qidi/q2-offload/q2-printer.sh sudoers
su mks -c "sudo -n /bin/bash /home/mks/q2-offload/q2-printer.sh detect" >/dev/null \
    || { echo "FAIL: passwordless rule does not match through the symlink"; exit 1; }
echo "== scenario 5: device names only Qidi's newest app knows"
W=/home/qidi/q2-offload
rm -f $W/katapult-main $W/katapult-box /dev/serial/by-id/*
touch /dev/serial/by-id/usb-Klipper_02.01.01.09_X-if00 /dev/serial/by-id/usb-Klipper_QIDI_BOX_V2_VCP-if00
out="$(SUDO_USER=mks bash $W/q2-printer.sh stock-check)"; echo "$out"
echo "$out" | grep -q "usb-Klipper_02.01.01.09_X" || { echo "FAIL: mainboard name not recognised"; exit 1; }
SUDO_USER=mks bash $W/q2-printer.sh deploy-katapult main $W/deployer/mcu-deployer.bin
SUDO_USER=mks bash $W/q2-printer.sh deploy-katapult box $W/deployer/mmu-deployer.bin
[ -e /dev/serial/by-id/usb-katapult_stm32f407xx_X-if00 ] && [ -e /dev/serial/by-id/usb-katapult_stm32f401xc_Y-if00 ] \
    || { echo "FAIL: deployers did not reach the bootloaders"; exit 1; }
echo "== scenario 6: ARP answered only by the interface owning the address (Ethernet + Wi-Fi)"
A=$(mktemp -d); mkdir -p $A/proc; echo 0 > $A/proc/arp_ignore; echo 0 > $A/proc/arp_announce
Q2_SYSCTL_DIR=$A/sysctl.d Q2_PROC_NET_DIR=$A/proc SUDO_USER=mks bash $W/q2-printer.sh arp-pin
[ "$(cat $A/proc/arp_ignore)" = 1 ] && [ "$(cat $A/proc/arp_announce)" = 2 ] || { echo "FAIL: ARP settings not applied now"; exit 1; }
grep -qx "net.ipv4.conf.all.arp_ignore = 1" $A/sysctl.d/90-q2-offload-arp.conf \
    && grep -qx "net.ipv4.conf.all.arp_announce = 2" $A/sysctl.d/90-q2-offload-arp.conf \
    || { echo "FAIL: ARP settings not kept for the next boot"; exit 1; }
# A read-only /proc (container, old kernel) still leaves the boot setting, without failing
out="$(Q2_SYSCTL_DIR=$A/sysctl2.d Q2_PROC_NET_DIR=$A/missing SUDO_USER=mks bash $W/q2-printer.sh arp-pin)"; echo "$out"
echo "$out" | grep -q "could not set arp_ignore now" && [ -s $A/sysctl2.d/90-q2-offload-arp.conf ] \
    || { echo "FAIL: arp-pin without a writable /proc"; exit 1; }
# Every update runs proxy-refresh: it must apply the ARP settings even when the unit is unchanged
mkdir -p /etc/systemd/system; cp "$REPO/printer/q2-serial-proxy@.service" $W/; cp $W/q2-serial-proxy@.service /etc/systemd/system/
echo 0 > $A/proc/arp_ignore
Q2_SYSCTL_DIR=$A/sysctl.d Q2_PROC_NET_DIR=$A/proc SUDO_USER=mks bash $W/q2-printer.sh proxy-refresh
[ "$(cat $A/proc/arp_ignore)" = 1 ] || { echo "FAIL: proxy-refresh does not apply the ARP settings"; exit 1; }
echo "== flashtool calls"; cat /tmp/flashtool.log
echo "flash simulation OK"
