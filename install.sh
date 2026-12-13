#!/usr/bin/env bash
# q2-offload: run Klipper for a Qidi Q2 + Qidi Box on another Linux machine.
#
# Run on the Klipper HOST (Debian 12/13, Ubuntu 22.04/24.04/26.04, x86_64 or arm64), as your normal user:
#   ./install.sh                 guided install (host stack, printer conversion, flashing)
#   ./install.sh update          bring host software and MCU firmware to this repo's VERSIONS
#                                (asks before flashing; without a flash Klipper is kept)
#   ./install.sh host            (re)install only the host software
#   ./install.sh printer         (re)configure only the printer board (proxies, HelixScreen)
#   ./install.sh flash           reflash the MCUs, then bring Klipper to the same version
#   ./install.sh status          show what is installed and running
#   ./install.sh use-new         take the new version of the config files an update kept (*.new)
#   ./install.sh check           check that every installed service answers
#   ./install.sh calibrate       check the load cell (three taps), then offer PID and input shaper
#
# Options:
#   --printer <ip>               printer IP address (asked otherwise)
#   --components <list>          comma list among: mainsail,fluidd,spoolman,autopa,detect
#                                (default: all)
#   --channel <stable|latest>    updates offered by Moonraker: versions promoted as stable
#                                (default), or every version that passes CI
#   --build-firmware             build the MCU firmware here instead of downloading it
#   --no-box                     printer without a Qidi Box: flash and connect only the
#                                mainboard and toolhead, no Happy Hare (saved; --box undoes it)
#   --yes                        answer yes to plain yes/no questions (flashing always asks)
#   --ci                         CI mode: host software only, no systemd/nginx/docker/printer
#
# Internal: "update --unattended --as-user <user>" is run as root by q2-offload.service
# when Moonraker has updated the q2-offload repo (see host/moonraker.conf).
set -Eeuo pipefail

Q2_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export Q2_ROOT

# Unattended root run: everything that follows works on the target user's home
UNATTENDED=0; AS_USER=""
for ((i = 1; i <= $#; i++)); do
    case "${!i}" in
        --unattended) UNATTENDED=1 ;;
        --as-user) j=$((i + 1)); AS_USER="${!j:-}" ;;
    esac
done
if [ "$UNATTENDED" = 1 ] && [ "$(id -u)" = 0 ]; then
    [ -n "$AS_USER" ] || { echo "ERROR: --unattended as root needs --as-user" >&2; exit 2; }
    HOME="$(getent passwd "$AS_USER" | cut -d: -f6)"
    [ -n "$HOME" ] || { echo "ERROR: no user ${AS_USER}" >&2; exit 2; }
    USER="$AS_USER"
    export HOME USER
fi
. "${Q2_ROOT}/scripts/lib.sh"
. "${Q2_ROOT}/scripts/host.sh"
. "${Q2_ROOT}/scripts/host-system.sh"
. "${Q2_ROOT}/scripts/remote.sh"
. "${Q2_ROOT}/scripts/verify.sh"
. "${Q2_ROOT}/scripts/calibrate.sh"

ALL_COMPONENTS=mainsail,fluidd,spoolman,autopa,detect
SETTINGS="${STATE_DIR}/settings.env"

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

command="install"
case "${1:-}" in
    install|update|host|printer|flash|status|check|calibrate|use-new|_update-check|_update-user) command="$1"; shift ;;
    -h|--help) usage ;;
esac
while [ $# -gt 0 ]; do
    case "$1" in
        --printer) PRINTER_IP="${2:?}"; shift 2 ;;
        --components) COMPONENTS="${2:?}"; shift 2 ;;
        --channel) UPDATE_CHANNEL="${2:?}"; shift 2 ;;
        --build-firmware) BUILD_FIRMWARE=1; shift ;;
        --no-box) BOX=0; shift ;;
        --box) BOX=1; shift ;;
        --yes|-y) ASSUME_YES=1; shift ;;
        --ci) Q2_CI=1; shift ;;
        --unattended) shift ;;
        --as-user) shift 2 ;;
        -h|--help) usage ;;
        *) warn "unknown option $1"; usage 2 ;;
    esac
done

# Saved answers from a previous run; options given on the command line win
cli_printer="${PRINTER_IP:-}"; cli_components="${COMPONENTS:-}"; cli_channel="${UPDATE_CHANNEL:-}"
cli_box="${BOX:-}"
# shellcheck disable=SC1090
[ -f "$SETTINGS" ] && . "$SETTINGS"
# remote.sh computed this before the saved account was known
PRINTER_USER="${PRINTER_USER:-mks}"; PRINTER_WORK="/home/${PRINTER_USER}/q2-offload"
[ -n "$cli_printer" ] && PRINTER_IP="$cli_printer"
[ -n "$cli_components" ] && COMPONENTS="$cli_components"
[ -n "$cli_channel" ] && UPDATE_CHANNEL="$cli_channel"
[ -n "$cli_box" ] && BOX="$cli_box"
BOX="${BOX:-1}"
# PrintGuard was the failure detection before detect/ replaced it (host_retire_printguard)
[ -n "${COMPONENTS:-}" ] && COMPONENTS="$(echo ",${COMPONENTS}," | sed 's/,printguard,/,detect,/; s/^,//; s/,$//')"

# Web UI ports, saved in settings.env. New installs (and CI, which saves no settings) get
# Mainsail on 80 and Fluidd on 81. Installs from before the ports were saved (settings.env
# or the nginx site already there) had Fluidd on 80 and keep it, so bookmarks still work.
if [ -z "${MAINSAIL_PORT:-}" ] || [ -z "${FLUIDD_PORT:-}" ]; then
    if [ -f "$SETTINGS" ] || [ -e "$NGINX_SITE" ]; then
        FLUIDD_PORT=80; MAINSAIL_PORT=81
    else
        MAINSAIL_PORT=80; FLUIDD_PORT=81
    fi
fi
case "${MAINSAIL_PORT}:${FLUIDD_PORT}" in
    80:81|81:80) ;;
    *) die "MAINSAIL_PORT and FLUIDD_PORT in ${SETTINGS} must be 80 and 81, one each" ;;
esac

Q2_ORIGIN="$(git -C "$Q2_ROOT" remote get-url origin 2>/dev/null || echo https://github.com/cedbossneo/q2-offload.git)"
Q2_GITHUB_REPO="$(echo "$Q2_ORIGIN" | sed -E 's#(git@github.com:|https://github.com/)##; s#\.git$##')"

save_settings() {
    [ "$(id -u)" = 0 ] && return 0  # unattended root phase: the user phase already saved them
    mkdir -p "$STATE_DIR"
    cat > "$SETTINGS" <<EOF
PRINTER_IP=${PRINTER_IP}
PRINTER_USER=${PRINTER_USER:-mks}
HOST_IP=${HOST_IP}
COMPONENTS=${COMPONENTS}
UPDATE_CHANNEL=${UPDATE_CHANNEL}
MAINSAIL_PORT=${MAINSAIL_PORT}
FLUIDD_PORT=${FLUIDD_PORT}
BOX=${BOX}
EOF
}

# Update channel, asked on an interactive install. Installs from before the channels
# followed every version of main: they get "latest", the closest to that.
choose_channel() {
    local reply
    if [ "$command" = install ] && [ -z "$cli_channel" ] && [ "${ASSUME_YES:-0}" != 1 ] \
        && [ -t 0 ] && ! in_ci && [ ! -f "$SETTINGS" ]; then
        printf '\n%sUpdates offered in Mainsail/Fluidd%s\n' "${C_INFO}" "${C_OFF}"
        echo "  1) stable: versions tested on a printer by the maintainer (recommended)"
        echo "  2) latest: every version that passes the automatic tests"
        read -r -p "Choice [1]: " reply
        [ "$reply" = 2 ] && UPDATE_CHANNEL=latest
    fi
    if [ -z "${UPDATE_CHANNEL:-}" ]; then
        if [ -f "$SETTINGS" ]; then UPDATE_CHANNEL=latest; else UPDATE_CHANNEL=stable; fi
    fi
    case "$UPDATE_CHANNEL" in
        stable|latest) ;;
        *) die "unknown channel '${UPDATE_CHANNEL}' (valid: stable, latest)" ;;
    esac
}

# Component menu, shown on an interactive install unless --components was given. Starts
# from the previous selection (settings.env) or from everything.
COMPONENT_HELP=(
    "mainsail|Mainsail web interface (port ${MAINSAIL_PORT})"
    "fluidd|Fluidd web interface (port ${FLUIDD_PORT})"
    "spoolman|Spoolman spool inventory, filled by the Box NFC tags (Docker, port 7912)"
    "autopa|autopa: pressure advance calibration with the load cell"
    "detect|Failure detection: Obico's detector watches the camera, pauses failing prints (Docker, 1 GB disk)"
)

choose_components() {
    local sel=",${COMPONENTS-$ALL_COMPONENTS}," i entry name reply n
    while true; do
        printf '\n%sComponents to install%s (Klipper and Moonraker are always installed, Happy Hare with a Box)\n' "${C_INFO}" "${C_OFF}"
        i=1
        for entry in "${COMPONENT_HELP[@]}"; do
            name="${entry%%|*}"
            printf '  %d) [%s] %s\n' "$i" "$([[ "$sel" == *",${name},"* ]] && echo x || echo ' ')" "${entry#*|}"
            i=$((i + 1))
        done
        read -r -p "Numbers to toggle (e.g. 2 5), Enter to continue: " reply
        [ -z "$reply" ] && break
        for n in $reply; do
            [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#COMPONENT_HELP[@]}" ] \
                || { warn "ignored '${n}'"; continue; }
            name="${COMPONENT_HELP[$((n - 1))]%%|*}"
            if [[ "$sel" == *",${name},"* ]]; then sel="${sel/,${name},/,}"; else sel="${sel}${name},"; fi
        done
    done
    # Keep the canonical order. An "if", not "&&": with the last component left out the
    # loop would end on a failed test and set -e would stop the install.
    COMPONENTS=""
    for name in ${ALL_COMPONENTS//,/ }; do
        if [[ "$sel" == *",${name},"* ]]; then COMPONENTS="${COMPONENTS:+${COMPONENTS},}${name}"; fi
    done
}

preflight() {
    if [ "$UNATTENDED" != 1 ]; then
        [ "$(id -u)" != 0 ] || die "run as your normal user (sudo is used where needed), not as root"
        in_ci || sudo -v || die "sudo is required"
    fi
    command -v apt-get >/dev/null || die "only Debian/Ubuntu hosts are supported"
    if [ "$command" = install ] && [ -z "$cli_components" ] && [ "${ASSUME_YES:-0}" != 1 ] \
        && [ -t 0 ] && ! in_ci; then
        choose_components
    fi
    COMPONENTS="${COMPONENTS-$ALL_COMPONENTS}"
    choose_channel
    local c
    for c in ${COMPONENTS//,/ }; do
        [[ ",${ALL_COMPONENTS}," == *",${c},"* ]] || die "unknown component '${c}' (valid: ${ALL_COMPONENTS})"
    done
    if in_ci; then
        PRINTER_IP="${PRINTER_IP:-192.0.2.10}"; HOST_IP="${HOST_IP:-192.0.2.20}"
        return 0
    fi
    if [ -z "${PRINTER_IP:-}" ]; then
        [ -t 0 ] || die "pass --printer <ip>"
        read -r -p "Printer IP address: " PRINTER_IP
    fi
    [[ "$PRINTER_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid printer IP '${PRINTER_IP}'"
    HOST_IP="$(ip -4 route get "$PRINTER_IP" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' || true)"
    [ -n "$HOST_IP" ] || die "no route to ${PRINTER_IP}"
    save_settings
}

banner() {
    cat <<EOF
${C_INFO}q2-offload${C_OFF} — Klipper ${KLIPPER_REF:0:9}, Happy Hare ${HAPPY_HARE_RELEASE}, firmware $(firmware_id)
  printer ${PRINTER_IP}   host ${HOST_IP}   components ${COMPONENTS}$(has_box || echo '   no Qidi Box')
EOF
}

wait_ready() {
    local state
    info "Waiting for Klipper to connect to the $(has_box && echo three MCUs || echo mainboard and toolhead) (up to 2 minutes)"
    for _ in $(seq 1 60); do
        state="$(curl -s localhost:7125/printer/info 2>/dev/null | sed -n 's/.*"state": *"\([a-z]*\)".*/\1/p')"
        [ "$state" = ready ] && { ok "Klipper is ready"; return 0; }
        sleep 2
    done
    warn "Klipper is not ready (state: ${state:-unknown}); check ${DATA}/logs/klippy.log"
    return 1
}

printing() {
    curl -s "localhost:7125/printer/objects/query?print_stats=state" 2>/dev/null \
        | grep -Eq '"state": *"(printing|paused)"'
}

do_install() {
    preflight
    banner
    cat <<EOF

This will:
  1. install Klipper, Moonraker, Happy Hare and the selected components on THIS machine
  2. convert the printer board into a serial proxy (its own Klipper/Moonraker stop)
  3. flash the mainboard, toolhead$(has_box && echo ' and Qidi Box') MCUs
Read https://cedbossneo.github.io/q2-offload/docs/start/before-you-start/ first. A backup of the printer config is made before step 2.
EOF
    confirm "Continue?" n || exit 0
    # Box present or not decides the whole host setup: checked before anything is installed
    in_ci || { printer_ssh_key; printer_check_box switch; }
    host_install_all
    host_firmware
    printer_prepare
    proot backup
    if [ -z "$(printer_firmware_id)" ] \
        && confirm "Is this the first conversion from Qidi's STOCK firmware?" y; then
        # Also safe on a partly converted printer: MCUs already running Katapult are skipped
        printer_check_stock
        printer_fetch_deployers
        printer_convert deploy
    else
        printer_convert
    fi
    printer_proxies
    host_start
    wait_ready || true
    host_ui_defaults
    printer_helixscreen
    if klipper_ready; then
        load_cell_check || true
        calibrate_offer
    fi
    local healthy=0
    verify_install || healthy=1
    kept_configs_report
    final_notes "$healthy"
}

do_update() {
    preflight
    banner
    printing && die "a print is running: update after it ends"
    KEEP_KLIPPER=0
    if ! firmware_matches; then
        cat <<EOF

${C_WARN}This update changes the firmware of the printer boards${C_OFF} ($(printer_firmware_id) -> $(firmware_id)).
Klipper and the boards must run the same version. Flash now (stay next to the printer,
you will be asked to type FLASH), or update everything else and keep the current Klipper
until "./install.sh flash".
EOF
        confirm "Flash the printer boards now?" y || KEEP_KLIPPER=1
    fi
    host_install_all
    if [ "$KEEP_KLIPPER" = 0 ] && ! firmware_matches; then
        host_firmware
        printer_prepare
        printer_convert
        proot proxies-start
    fi
    printer_proxy_refresh
    host_start
    wait_ready || true
    printer_helixscreen_update
    [ "$KEEP_KLIPPER" = 1 ] && warn "Klipper kept at $(klipper_version): run ./install.sh flash to move to $(firmware_id)"
    local healthy=0
    verify_install || healthy=1
    kept_configs_report
    return "$healthy"
}

# Host Klipper and MCU firmware are built from the same tree: without a flash, the host
# keeps the Klipper it has. CI has no printer.
firmware_matches() { in_ci || [ "$(printer_firmware_id)" = "$(firmware_id)" ]; }
klipper_version() { git -C "${HOME}/klipper" describe --tags --always 2>/dev/null || echo unknown; }

# Unattended update (q2-offload.service), root part. Flashing needs someone at the
# printer, so it never flashes: when the MCU firmware would change, everything else is
# updated and Klipper stays at the version of the flashed firmware (user part).
do_update_unattended() {
    [ "$(id -u)" = 0 ] || die "--unattended runs as root (q2-offload.service)"
    exec 9> /run/q2-offload-update.lock
    flock -n 9 || die "an update is already running"
    echo "===== $(date -Is) q2-offload update"
    run_user() {
        runuser -u "$AS_USER" -- env HOME="$HOME" USER="$AS_USER" PATH=/usr/local/bin:/usr/bin:/bin \
            "${Q2_ROOT}/install.sh" "$@" --unattended
    }
    local rc=0
    run_user _update-check || rc=$?
    case "$rc" in
        0) ;;
        11) return 0 ;;  # print running: already reported
        *) notify "update check failed (logs/q2-offload-update.log)"; return 1 ;;
    esac
    notify "updating Klipper, Happy Hare and the web clients, Klipper will restart"
    run_user _update-user || { notify "update FAILED (logs/q2-offload-update.log)"; return 1; }
    # Root phase: system packages, nginx, containers, units, restarts
    preflight
    moonraker_sysdeps
    host_nginx
    host_spoolman
    host_retire_printguard
    if has detect; then host_obico_ml_api; else host_drop_obico_ml_api; fi
    host_services
    host_system_updates
    systemctl restart klipper
    systemctl restart q2-link-watch
    has detect && systemctl restart q2-detect
    if [ -e "${STATE_DIR}/moonraker-changed" ]; then
        rm -f "${STATE_DIR}/moonraker-changed"
        systemctl restart moonraker
        sleep 5
    fi
    wait_ready || true
    local configs=()
    mapfile -t configs < <(kept_configs_lines)
    if [ -f "${STATE_DIR}/klipper-kept" ]; then
        local kept
        kept="$(cat "${STATE_DIR}/klipper-kept")"
        rm -f "${STATE_DIR}/klipper-kept"
        notify_dialog "update done, Klipper kept at its current version" \
            "Everything was updated except Klipper: the new Klipper needs the printer boards flashed (${kept:-unknown} -> $(firmware_id)), which is never done from here." \
            "Your printer works as before. To get the new Klipper, when no print is running and you are next to the printer, open a terminal on a computer and run:" \
            "ssh ${USER}@${HOST_IP}" \
            "cd ~/q2-offload && ./install.sh flash" \
            "${configs[@]}"
    elif [ "${#configs[@]}" -gt 0 ]; then
        notify_dialog "update done, some config files kept" "${configs[@]}"
    else
        notify "update done (firmware $(firmware_id))"
    fi
}

# User part 1: nothing is changed during a print. Moonraker already shows the new
# version, so the user is told how to apply it afterwards.
do_update_check() {
    preflight
    if printing; then
        notify_dialog "update not applied, a print is running" \
            "Nothing was changed. After the print, open a terminal on a computer and run:" \
            "ssh ${USER}@${HOST_IP}" "cd ~/q2-offload && ./install.sh update"
        return 11
    fi
}

# User part 2: everything under the user's home
do_update_user() {
    preflight
    rm -f "${STATE_DIR}/klipper-kept"
    if firmware_matches; then
        host_klipper
    else
        echo "$(printer_firmware_id)" > "${STATE_DIR}/klipper-kept"
        info "MCU firmware would change: Klipper kept at $(klipper_version)"
    fi
    host_moonraker_update
    host_extensions
    host_config
    host_happy_hare
    host_autopa
    host_detect_env
    host_web_clients
    # Klipper restarts in the root phase, after the proxies
    printer_proxy_refresh
    printer_helixscreen_update
}

do_status() {
    [ -f "$SETTINGS" ] || die "not installed yet"
    banner
    echo "MCU firmware on the printer: $(printer_firmware_id || echo unknown)"
    systemctl --no-pager --no-legend list-units 'klipper*' 'moonraker*' 'q2-serial-bridge@*' 'nginx*' || true
    curl -s localhost:7125/printer/info | sed -n 's/.*"state": *"\([a-z]*\)".*/Klipper state: \1/p'
    pssh "sudo -n bash ${PRINTER_WORK}/q2-printer.sh status" 2>/dev/null || proot status
}

final_notes() {
    if [ "${1:-0}" = 0 ]; then
        printf '\n%sDone.%s\n' "${C_OK}" "${C_OFF}"
    else
        printf '\n%sDone, but some checks failed (see above).%s\n' "${C_WARN}" "${C_OFF}"
    fi
    has mainsail && echo "  Mainsail    $(web_url "$MAINSAIL_PORT")/"
    has fluidd && echo "  Fluidd      $(web_url "$FLUIDD_PORT")/"
    has autopa && echo "  autopa      $(web_url "$(web_port)")/autopa/"
    has spoolman && echo "  Spoolman    http://${HOST_IP}:7912/"
    has detect && echo "  Detection   $(web_url "$(web_port)")/detect/"
    cat <<EOF

Next: the calibrations left to do (bed$(has_box && echo ', Box')): https://cedbossneo.github.io/q2-offload/docs/install/calibrate/
Update later from the update manager in Mainsail/Fluidd, or with ./install.sh update
EOF
}

case "$command" in
    install) do_install ;;
    update) if [ "$UNATTENDED" = 1 ] && [ "$(id -u)" = 0 ]; then do_update_unattended; else do_update; fi ;;
    _update-check) do_update_check ;;
    _update-user) do_update_user ;;
    host) preflight; banner; host_install_all; in_ci || host_start; kept_configs_report ;;
    printer) preflight; printer_prepare; printer_proxies; printer_helixscreen ;;
    flash) preflight; printing && die "a print is running"; host_firmware; printer_prepare; printer_convert
        host_klipper; proot proxies-start; host_start ;;
    status) do_status ;;
    use-new) [ -f "$SETTINGS" ] || in_ci || die "not installed yet"
        printing && die "a print is running: run it after the print"; use_new_configs ;;
    check) [ -f "$SETTINGS" ] || die "not installed yet"; verify_install ;;
    calibrate) [ -f "$SETTINGS" ] || die "not installed yet"
        printing && die "a print is running"; klipper_ready || die "Klipper is not ready"
        load_cell_check || true; calibrate_offer ;;
esac
