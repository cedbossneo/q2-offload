#!/usr/bin/env bash
# Runs ON the Qidi Q2 printer board (stock Qidi OS, user mks), copied there by install.sh.
# Every subcommand is idempotent. Run as root (install.sh uses: ssh -t ... sudo bash ...).
#
#   q2-printer.sh backup
#   q2-printer.sh detect
#   q2-printer.sh proxy-install <klipper-host-ip>
#   q2-printer.sh stock-stop | stock-start
#   q2-printer.sh proxies-start | proxies-stop
#   q2-printer.sh proxy-refresh                    (install a newer proxy unit, restart the proxies)
#   q2-printer.sh arp-pin                          (Ethernet + Wi-Fi: answer ARP only on the owning interface)
#   q2-printer.sh katapult-status <main|thr|box>
#   q2-printer.sh stock-check                      (can a first conversion run? flashes nothing)
#   q2-printer.sh deploy-katapult <main|thr|box> <deployer.bin>
#   q2-printer.sh flash <main|thr|box> <firmware-dir>
#   q2-printer.sh convert <firmware-id> [deploy]   (deploy Katapult if needed, flash all MCUs)
#   q2-printer.sh setup <klipper-host-ip>          (proxy-install + stock-stop + proxies-start + sudoers)
#   q2-printer.sh sudoers                          (passwordless sudo for this script only)
#   q2-printer.sh status
#   q2-printer.sh helixscreen-restart
#   q2-printer.sh helixscreen-update <owner/repo> <version>   (HelixScreen's installer, settings kept)
set -Eeuo pipefail

# Stock firmware 01.01.02.x moves /home/mks to /home/qidi and leaves a symlink. Resolve it:
# ownership has to be read on the real directory, not on the link.
stock_home() {
    [ -n "${Q2_PRINTER_HOME:-}" ] && { echo "$Q2_PRINTER_HOME"; return; }
    if [ -e /home/mks ]; then readlink -f /home/mks; else echo /home/qidi; fi
}
USER_HOME="$(stock_home)"
WORK="${USER_HOME}/q2-offload"
FLASHTOOL="${WORK}/flashtool.py"
STOCK_SERVICES="klipper klipper-mcu moonraker makerbase-client qidi-client qidi-tuning algo_app"
THR_DEVICE=/dev/ttyS4
THR_BAUD=500000
# Printer without a Qidi Box: install.sh creates this marker (--no-box). Only the mainboard
# and the toolhead are flashed and proxied.
if [ -e "${WORK}/no-box" ]; then
    MCUS="main thr"; PROXIES="main thr"
else
    MCUS="main thr box"; PROXIES="main thr mmu"
fi

# Katapult application offsets: the firmware must be linked for exactly these.
declare -A OFFSET=([main]=0x8008000 [thr]=0x8002000 [box]=0x8004000)
declare -A MCU_TYPE=([main]=stm32f407xx [thr]=stm32f103xe [box]=stm32f401xc)
declare -A PORT=([main]=7001 [thr]=7002 [mmu]=7003)

info() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (sudo)"
# The account the installer logs in with: not always the owner of the home directory
work_owner() { echo "${SUDO_USER:-$(stat -c %U "$USER_HOME")}"; }
mkdir -p "$WORK"
# The installer copies files here as the user: keep everything theirs, even what an
# earlier root run created
chown -R "$(work_owner)": "$WORK"

# Stock Qidi OS is Debian 11 with stale (or no) package lists, and bullseye is being moved
# to archive.debian.org. Refresh the lists; if a package is still missing, switch the
# sources to the archive (old list kept as sources.list.q2-offload.bak) and retry.
apt_install() {
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq "$@" >/dev/null 2>&1 && return 0
    info "Debian mirror lacks $*; switching apt to archive.debian.org"
    [ -f /etc/apt/sources.list.q2-offload.bak ] || cp /etc/apt/sources.list /etc/apt/sources.list.q2-offload.bak
    cat > /etc/apt/sources.list <<'SRC'
deb http://archive.debian.org/debian bullseye main contrib
deb http://archive.debian.org/debian bullseye-updates main contrib
deb http://archive.debian.org/debian bullseye-backports main contrib
deb http://archive.debian.org/debian-security bullseye-security main contrib
SRC
    echo 'Acquire::Check-Valid-Until "false";' > /etc/apt/apt.conf.d/99-q2-offload-archive
    apt-get update -qq >/dev/null || die "apt-get update failed (no internet on the printer?)"
    apt-get install -y -qq "$@" >/dev/null || die "cannot install $*"
}

python_bin() {
    # Klipper's venv on the stock image has pyserial; fall back to python3 + python3-serial
    if [ -x "${USER_HOME}/klippy-env/bin/python" ]; then
        echo "${USER_HOME}/klippy-env/bin/python"
    else
        python3 -c 'import serial' 2>/dev/null || apt_install python3-serial
        echo python3
    fi
}

# One device or nothing; fails on ambiguity (two boxes, leftovers...)
one_device() {
    local matches=()
    shopt -s nullglob
    # shellcheck disable=SC2206  # $1 is a glob pattern, expanded on purpose
    matches=($1)
    shopt -u nullglob
    [ "${#matches[@]}" -le 1 ] || die "several devices match $1: ${matches[*]}"
    [ "${#matches[@]}" -eq 1 ] && echo "${matches[0]}"
    return 0
}

klipper_device() {
    case "$1" in
        main) one_device "/dev/serial/by-id/usb-Klipper_${MCU_TYPE[main]}_*-if00" ;;
        box)  one_device "/dev/serial/by-id/usb-Klipper_${MCU_TYPE[box]}_*-if00" ;;
        thr)  echo "$THR_DEVICE" ;;
    esac
}

katapult_device() {
    case "$1" in
        main|box) one_device "/dev/serial/by-id/usb-katapult_${MCU_TYPE[$1]}_*-if00" ;;
        thr) echo "$THR_DEVICE" ;;
    esac
}

flashtool() {
    [ -f "$FLASHTOOL" ] || die "missing $FLASHTOOL (install.sh copies it)"
    "$(python_bin)" "$FLASHTOOL" "$@"
}

cmd_backup() {
    local out
    out="${WORK}/backup-$(date +%Y%m%d-%H%M%S).tgz"
    systemctl list-unit-files --type=service --state=enabled --no-legend > "${WORK}/enabled-services.txt"
    tar czf "$out" -C "$USER_HOME" --ignore-failed-read printer_data/config \
        q2-offload/enabled-services.txt 2>/dev/null || true
    [ "$(tar tzf "$out" 2>/dev/null | wc -l)" -gt 1 ] || die "backup ${out} is empty, stopping"
    chown -R "$(work_owner)": "$WORK"
    info "backup: $out"
}

cmd_detect() {
    local d
    for m in main thr box; do
        d="$(klipper_device "$m")"
        printf '%-5s klipper : %s\n' "$m" "${d:-<none>}"
        d="$(katapult_device "$m")"
        [ "$m" = thr ] || printf '%-5s katapult: %s\n' "$m" "${d:-<none>}"
    done
    ls -l /dev/serial/by-id/ 2>/dev/null || true
}

cmd_proxy_install() {
    local host="${1:?klipper host ip}" main box
    command -v socat >/dev/null || { info "installing socat"; apt_install socat; }
    main="$(klipper_device main)"
    [ -n "$main" ] || die "mainboard not found as usb-Klipper_${MCU_TYPE[main]} (flash it first)"
    mkdir -p /etc/q2-serial-proxy
    printf 'DEVICE=%s\nPORT=%s\nALLOW=%s/32\nSERIAL_OPTS=\n' "$main" "${PORT[main]}" "$host" > /etc/q2-serial-proxy/main.env
    printf 'DEVICE=%s\nPORT=%s\nALLOW=%s/32\nSERIAL_OPTS=,b%s\n' "$THR_DEVICE" "${PORT[thr]}" "$host" "$THR_BAUD" > /etc/q2-serial-proxy/thr.env
    if [[ " $PROXIES " == *" mmu "* ]]; then
        box="$(klipper_device box)"
        [ -n "$box" ] || die "Qidi Box not found as usb-Klipper_${MCU_TYPE[box]} (flash it first, or install with --no-box)"
        printf 'DEVICE=%s\nPORT=%s\nALLOW=%s/32\nSERIAL_OPTS=\n' "$box" "${PORT[mmu]}" "$host" > /etc/q2-serial-proxy/mmu.env
    else
        rm -f /etc/q2-serial-proxy/mmu.env
    fi
    install -m 644 "${WORK}/q2-serial-proxy@.service" /etc/systemd/system/
    systemctl daemon-reload
    info "proxies configured for host ${host}"
}

cmd_stock_stop() {
    for s in $STOCK_SERVICES; do
        systemctl list-unit-files "${s}.service" --no-legend | grep -q . || continue
        systemctl disable --now "$s" >/dev/null 2>&1 || true
        info "stopped and disabled ${s}"
    done
}

cmd_stock_start() {
    cmd_proxies_stop
    for s in $STOCK_SERVICES; do
        systemctl list-unit-files "${s}.service" --no-legend | grep -q . || continue
        systemctl enable --now "$s" >/dev/null 2>&1 || true
        info "enabled ${s}"
    done
}

cmd_proxies_start() {
    local units=() p
    for p in $PROXIES; do units+=("q2-serial-proxy@${p}"); done
    # No Box: a proxy left from a Box install would only fail in a loop
    [[ " $PROXIES " == *" mmu "* ]] || systemctl disable --now q2-serial-proxy@mmu >/dev/null 2>&1 || true
    systemctl enable "${units[@]}"
    # restart, not --now: a running proxy would keep an old ALLOW range
    systemctl restart "${units[@]}"
    info "proxies running (${PROXIES})"
}

# Ethernet and Wi-Fi on the same network: by default Linux answers ARP for the Ethernet
# address from the Wi-Fi too, the router may keep the Wi-Fi MAC, and the MCU links then
# come in over Wi-Fi (tens of ms of jitter: "Timer too close"). Answer ARP only from the
# interface that owns the address, and announce it only from there. Applied now and at boot.
ARP_SYSCTL_DIR="${Q2_SYSCTL_DIR:-/etc/sysctl.d}"
ARP_PROC_DIR="${Q2_PROC_NET_DIR:-/proc/sys/net/ipv4/conf/all}"
declare -A ARP_SETTINGS=([arp_ignore]=1 [arp_announce]=2)

cmd_arp_pin() {
    local key conf="${ARP_SYSCTL_DIR}/90-q2-offload-arp.conf"
    mkdir -p "$ARP_SYSCTL_DIR"
    {
        echo '# q2-offload: answer ARP only on the interface that owns the address (Ethernet + Wi-Fi)'
        for key in arp_ignore arp_announce; do
            echo "net.ipv4.conf.all.${key} = ${ARP_SETTINGS[$key]}"
        done
    } > "$conf"
    for key in arp_ignore arp_announce; do
        echo "${ARP_SETTINGS[$key]}" 2>/dev/null > "${ARP_PROC_DIR}/${key}" \
            || info "could not set ${key} now (applied at the next boot)"
    done
    info "ARP answered only by the interface owning the address (${conf})"
}

# An update brings a newer proxy unit: install it and restart the proxies, nothing if unchanged.
cmd_proxy_refresh() {
    local unit=/etc/systemd/system/q2-serial-proxy@.service
    [ -f "$unit" ] || die "the proxies are not set up yet (./install.sh printer)"
    cmd_arp_pin
    if cmp -s "${WORK}/q2-serial-proxy@.service" "$unit"; then
        info "proxy unit up to date"
        return 0
    fi
    install -m 644 "${WORK}/q2-serial-proxy@.service" "$unit"
    systemctl daemon-reload
    cmd_proxies_start
}

cmd_proxies_stop() {
    systemctl disable --now q2-serial-proxy@main q2-serial-proxy@thr q2-serial-proxy@mmu >/dev/null 2>&1 || true
}

# Print Katapult status and check the application offset and MCU type.
cmd_katapult_status() {
    local m="${1:?main|thr|box}" dev out
    dev="$(katapult_device "$m")"
    [ -n "$dev" ] || die "${m}: no Katapult device (is the MCU in its bootloader?)"
    if [ "$m" = thr ]; then
        out="$(flashtool -d "$dev" -b "$THR_BAUD" -s 2>&1 | tr -d '\0')" || { echo "$out" >&2; die "${m}: flashtool status failed"; }
    else
        out="$(flashtool -d "$dev" -s 2>&1 | tr -d '\0')" || { echo "$out" >&2; die "${m}: flashtool status failed"; }
    fi
    echo "$out"
    echo "$out" | grep -Eqi "Application Start: 0x0*${OFFSET[$m]#0x}([^0-9a-f]|$)" \
        || die "${m}: Katapult application offset is not ${OFFSET[$m]}, refusing to flash"
    echo "$out" | grep -qi "MCU type: ${MCU_TYPE[$m]}" \
        || die "${m}: Katapult reports another MCU type than ${MCU_TYPE[$m]}"
    touch "$(katapult_marker "$m")"
    info "${m}: Katapult OK (${OFFSET[$m]}, ${MCU_TYPE[$m]})"
}

# Nothing may talk to the MCUs while flashing: stock Klipper, the stock UI or our proxies.
release_devices() {
    local s
    cmd_proxies_stop
    for s in $STOCK_SERVICES; do systemctl stop "$s" 2>/dev/null || true; done
}

refuse_if_busy() {
    local dev="$1" holders
    [ -e "$dev" ] || return 0
    holders="$(fuser "$dev" 2>/dev/null || true)"
    [ -z "$holders" ] || die "${dev} is still in use by pid(s)${holders}; stop them first"
}

wait_katapult() {
    local m="$1"
    for _ in $(seq 1 30); do
        [ -n "$(katapult_device "$m")" ] && return 0
        sleep 0.5
    done
    die "${m}: Katapult did not show up"
}

# Reboot a running Klipper MCU into Katapult and wait for the bootloader.
enter_katapult() {
    local m="$1" dev
    dev="$(katapult_device "$m")"
    if [ "$m" != thr ] && [ -n "$dev" ]; then return 0; fi
    dev="$(klipper_device "$m")"
    [ -n "$dev" ] || die "${m}: neither Klipper nor Katapult device found"
    refuse_if_busy "$dev"
    info "${m}: requesting the bootloader on ${dev}"
    if [ "$m" = thr ]; then
        # A UART has no USB descriptor to wait for: give Katapult a moment to start
        flashtool -d "$dev" -b "$THR_BAUD" -r
        sleep 1
        return 0
    fi
    flashtool -d "$dev" -r
    wait_katapult "$m"
}

cmd_flash() {
    local m="${1:?main|thr|box}" fwdir="${2:?firmware dir}" dev bin
    bin="${fwdir}/${m}/klipper.bin"
    [ -s "$bin" ] || die "missing firmware $bin"
    [ -s "${fwdir}/${m}/klipper.dict" ] || die "missing ${fwdir}/${m}/klipper.dict"
    grep -Eq "\"MCU\": *\"${MCU_TYPE[$m]}\"" "${fwdir}/${m}/klipper.dict" \
        || die "${bin} is not built for ${MCU_TYPE[$m]}, refusing to flash"
    release_devices
    enter_katapult "$m"
    cmd_katapult_status "$m"
    dev="$(katapult_device "$m")"
    info "${m}: flashing $(basename "$bin")"
    if [ "$m" = thr ]; then flashtool -d "$dev" -b "$THR_BAUD" -f "$bin"; else flashtool -d "$dev" -f "$bin"; fi
    info "${m}: flashed"
}

# First conversion from stock: a Katapult deployer goes through Qidi's bootloader, while the
# stock firmware still runs. Same steps as Qidi's mcu_update*.sh: reset into the bootloader
# (q2_stock_reset.py), wait for it, write with hid-flash, from the stock image if it has one,
# otherwise the copy of Qidi's that the installer put in the work directory.
# Marker written once Katapult is confirmed on an MCU. After a Klipper flash a USB MCU no
# longer shows up as Katapult, and its USB name cannot tell our Klipper from Qidi's stock
# one, so without the marker a resumed conversion would run the stock flash on our firmware.
katapult_marker() { echo "${WORK}/katapult-$1"; }

has_katapult() {
    local m="$1"
    [ -e "$(katapult_marker "$m")" ] && return 0
    if [ "$m" = thr ]; then
        flashtool -d "$THR_DEVICE" -b "$THR_BAUD" -s >/dev/null 2>&1
    else
        [ -n "$(katapult_device "$m")" ]
    fi
}

hid_flash_tool() {
    local tool
    for tool in "${USER_HOME}/hid-flash" "${WORK}/hid-flash"; do
        [ -x "$tool" ] && { echo "$tool"; return 0; }
    done
    return 1
}

first_device() {
    local dev pattern
    for pattern in "$@"; do
        dev="$(one_device "$pattern")"
        [ -n "$dev" ] && { echo "$dev"; return 0; }
    done
    return 0
}

# Where each MCU shows up running stock firmware, and in Qidi's bootloader
stock_app_device() {
    case "$1" in
        main) first_device '/dev/serial/by-id/usb-Klipper_QIDI_MAIN_*' '/dev/serial/by-id/usb-Klipper_02.01*' "/dev/serial/by-id/usb-Klipper_${MCU_TYPE[main]}_*" ;;
        box)  first_device '/dev/serial/by-id/usb-Klipper_QIDI_BOX_V2*-if00' "/dev/serial/by-id/usb-Klipper_${MCU_TYPE[box]}_*-if00" ;;
        thr)  echo "$THR_DEVICE" ;;
    esac
}

stock_boot_device() {
    case "$1" in
        main) first_device '/dev/serial/by-id/usb-*_DRIVER_BOOT*' '/dev/serial/by-id/usb-*-CDC_*' ;;
        box)  first_device '/dev/serial/by-id/usb-*MKS_COLOR*_BOOT*' '/dev/serial/by-id/usb-*_Virtual_ComPort_*' ;;
        thr)  echo "$THR_DEVICE" ;;
    esac
}

# Read only: no service stopped and nothing written to an MCU. Stops a first conversion
# before anything is flashed.
cmd_stock_check() {
    local m dev tool missing=0
    info "home: ${USER_HOME}, /home/mks: $(readlink /home/mks 2>/dev/null || echo directory), login: $(work_owner)"
    if tool="$(hid_flash_tool)"; then
        info "hid-flash: ${tool}"
        if ldd "$tool" 2>/dev/null | grep -q "not found"; then
            echo "MISSING: a library hid-flash needs: $(ldd "$tool" | grep "not found" | tr -s ' \t' ' ')"
            missing=1
        fi
    else
        echo "MISSING: hid-flash, the tool that writes through Qidi's bootloader"
        missing=1
    fi
    command -v python3 >/dev/null || [ -x "${USER_HOME}/klippy-env/bin/python" ] \
        || { echo "MISSING: Python"; missing=1; }
    for m in $MCUS; do
        if [ -e "$(katapult_marker "$m")" ]; then info "${m}: already on Katapult"; continue; fi
        dev="$(stock_app_device "$m")"
        if [ "$m" != thr ] && [ -n "$(katapult_device "$m")" ]; then info "${m}: already on Katapult"; continue; fi
        if [ -n "$dev" ] && [ -e "$dev" ]; then
            info "${m}: found on ${dev}"
        else
            echo "MISSING: the ${m} MCU"
            missing=1
        fi
    done
    [ "$missing" = 0 ] || die "this printer cannot be converted as is; nothing was flashed"
    info "ready for the first conversion"
}

cmd_deploy_katapult() {
    local m="${1:?main|thr|box}" bin="${2:?deployer.bin}" app boot tool
    [ -s "$bin" ] || die "missing deployer $bin"
    if has_katapult "$m"; then
        info "${m}: Katapult already installed, skipping the deployer"
        return 0
    fi
    tool="$(hid_flash_tool)" || die "hid-flash not found on this printer; nothing was flashed"
    # The stock firmware's dictionary is read below: stock Klipper must not hold the port
    release_devices
    app="$(stock_app_device "$m")"
    [ -n "$app" ] && [ -e "$app" ] || die "${m}: stock firmware not found (no MCU device)"
    if [ "$m" = thr ]; then
        "$(python_bin)" "${WORK}/q2_stock_reset.py" "$app" --baud "$THR_BAUD"
        sleep 2
    else
        "$(python_bin)" "${WORK}/q2_stock_reset.py" "$app"
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            boot="$(stock_boot_device "$m")"
            [ -n "$boot" ] && break
            sleep 1
        done
        [ -n "$boot" ] || die "${m}: Qidi's bootloader did not appear after the reset; nothing was flashed"
    fi
    [ "$m" = thr ] && boot="$THR_DEVICE"
    cd "$USER_HOME"
    HOME="$USER_HOME" "$tool" "$bin" "$boot" || die "${m}: hid-flash failed"
    if [ "$m" = thr ]; then sleep 2; else wait_katapult "$m"; fi
    cmd_katapult_status "$m"
}

# Whole firmware phase in one root session (one sudo password prompt)
cmd_convert() {
    local id="${1:?firmware id}" deploy="${2:-}" m file
    if [ "$deploy" = deploy ]; then
        for m in $MCUS; do
            file=mcu; [ "$m" = thr ] && file=thr; [ "$m" = box ] && file=mmu
            info "Katapult -> ${m}"
            cmd_deploy_katapult "$m" "${WORK}/deployer/${file}-deployer.bin"
        done
    fi
    for m in $MCUS; do
        cmd_flash "$m" "${WORK}/firmware"
    done
    echo "$id" > "${WORK}/firmware-id"
    chown "$(work_owner)": "${WORK}/firmware-id"
    info "MCUs (${MCUS}) on firmware ${id}"
}

# Let the printer user run this script (and only this one) as root without a password, so
# the host can drive it non-interactively. mks already has full sudo with the well-known
# stock password, so this grants nothing new.
cmd_sudoers() {
    local u tmp dir
    u="$(work_owner)"
    tmp="$(mktemp)"
    # sudo compares the path as typed: the installer calls it through /home/mks, a symlink on 01.01.02+
    {
        echo '# q2-offload: host-driven printer maintenance'
        for dir in "$WORK" /home/mks/q2-offload; do
            printf '%s ALL=(root) NOPASSWD: /bin/bash %s/q2-printer.sh *, /usr/bin/bash %s/q2-printer.sh *\n' "$u" "$dir" "$dir"
        done
    } | awk '!seen[$0]++' > "$tmp"
    visudo -cqf "$tmp" || die "invalid sudoers rule"
    install -m 440 "$tmp" /etc/sudoers.d/q2-offload
    rm -f "$tmp"
    info "sudo rule for ${u}: q2-printer.sh only"
}

# HelixScreen's own installer at that release, with --update: its settings, layout and Moonraker
# address are kept. As root, so the unattended update needs no sudo password; the installer
# still finds the existing install under the printer user's home.
cmd_helixscreen_update() {
    local repo="${1:?owner/repo}" version="${2:?version}"
    [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "bad HelixScreen repository: ${repo}"
    [[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "bad HelixScreen version: ${version}"
    curl -fsSL --retry 3 --connect-timeout 20 "https://github.com/${repo}/releases/download/${version}/install.sh" \
        | sh -s -- --update --version "$version"
}

cmd_setup() {
    cmd_proxy_install "${1:?klipper host ip}"
    cmd_arp_pin
    cmd_stock_stop
    cmd_proxies_start
    cmd_sudoers
}

cmd_status() {
    cmd_detect
    systemctl --no-pager --no-legend list-units 'q2-serial-proxy@*' || true
    for s in $STOCK_SERVICES; do
        printf '%-18s %s\n' "$s" "$(systemctl is-enabled "$s" 2>/dev/null || echo absent)"
    done
}

sub="${1:-}"; shift || true
case "$sub" in
    backup) cmd_backup ;;
    detect) cmd_detect ;;
    proxy-install) cmd_proxy_install "$@" ;;
    stock-stop) cmd_stock_stop ;;
    stock-start) cmd_stock_start ;;
    proxies-start) cmd_proxies_start ;;
    proxies-stop) cmd_proxies_stop ;;
    proxy-refresh) cmd_proxy_refresh ;;
    arp-pin) cmd_arp_pin ;;
    katapult-status) cmd_katapult_status "$@" ;;
    stock-check) cmd_stock_check "$@" ;;
    deploy-katapult) cmd_deploy_katapult "$@" ;;
    flash) cmd_flash "$@" ;;
    convert) cmd_convert "$@" ;;
    setup) cmd_setup "$@" ;;
    sudoers) cmd_sudoers ;;
    status) cmd_status ;;
    helixscreen-restart) systemctl restart helixscreen ;;
    helixscreen-update) cmd_helixscreen_update "$@" ;;
    *) sed -n '2,21p' "$0"; exit 2 ;;
esac
