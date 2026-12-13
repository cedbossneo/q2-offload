# shellcheck shell=bash
# Klipper host side of install.sh. Source after lib.sh; expects the settings variables
# (PRINTER_IP, HOST_IP, COMPONENTS...) to be set.

DATA="${HOME}/printer_data"
CFG="${DATA}/config"
# Stock Qidi Box tube, Box shared exit sensor to the toolhead (mm, measured on a Q2)
BOX_BOWDEN_LENGTH=763.2
STATE_DIR="${HOME}/.config/q2-offload"
MANIFEST="${STATE_DIR}/installed-files.sha256"
# Config files the last update kept because they were edited (or copied by hand), one path per
# line: the new version is next to each as .new. Shown at the end of the install or update.
KEPT_CONFIGS="${STATE_DIR}/kept-configs"
KLIPPY_ENV="${HOME}/klippy-env"
NGINX_SITE=/etc/nginx/sites-available/q2-offload

has() { [[ ",${COMPONENTS}," == *",$1,"* ]]; }

# Qidi Box present (default). --no-box saves BOX=0 in settings.env: no Box MCU, no Happy Hare.
has_box() { [ "${BOX:-1}" != 0 ]; }

# Serial bridges to the printer, one per MCU
bridge_units() {
    echo q2-serial-bridge@main:7001 q2-serial-bridge@thr:7002
    has_box && echo q2-serial-bridge@mmu:7003
    return 0
}

# Box includes of printer.cfg, active with a Box, commented out (and q2_nobox.cfg included)
# without one. Edits the file in place; idempotent. Returns 0 if the file changed.
printer_cfg_box_mode() {
    python3 - "$1" "$(has_box && echo 1 || echo 0)" <<'PY'
import re, sys
path, box = sys.argv[1], sys.argv[2] == '1'
s = open(path).read()
box_inc = r'\[include (?:mmu/[^\]]*|q2_box\.cfg|mmu_keep_dry\.cfg)\]'
nobox = '[include q2_nobox.cfg]'
if box:
    new = re.sub(r'^#no-box# (' + box_inc + ')', r'\1', s, flags=re.M)
    new = re.sub(r'^' + re.escape(nobox) + r'\n', '', new, flags=re.M)
else:
    new = re.sub(r'^(' + box_inc + ')', r'#no-box# \1', s, flags=re.M)
    if not re.search(r'^' + re.escape(nobox), new, re.M):
        anchor = re.search(r'^\[include q2_mainline_helpers\.cfg\]\n', new, re.M)
        if anchor is None:
            anchor = re.search(r'^\[include [^\]]*\]\n(?![\s\S]*^\[include )', new, re.M)
        pos = anchor.end() if anchor else 0
        new = new[:pos] + nobox + '\n' + new[pos:]
if new == s:
    sys.exit(1)
open(path, 'w').write(new)
PY
}

# Port of the nginx server that also serves the Box page, autopa and the Moonraker API:
# 80, unless the only web client installed is the one on the other port (see host_nginx)
web_port() {
    if has mainsail && ! has fluidd; then echo "$MAINSAIL_PORT"
    elif has fluidd && ! has mainsail; then echo "$FLUIDD_PORT"
    else echo 80; fi
}

# web_url <port>: base URL of the host on that port, without ":80"
web_url() { if [ "$1" = 80 ]; then echo "http://${HOST_IP}"; else echo "http://${HOST_IP}:$1"; fi; }

# The unattended update runs its root phase as root: sudo is then a no-op
# (env keeps "sudo VAR=value cmd" working).
if [ "$(id -u)" = 0 ]; then sudo() { env "$@"; }; fi

# Tell the user in the Mainsail/Fluidd console and in logs/q2-offload-update.log
notify() {
    echo "q2-offload: $*"
    curl -s -o /dev/null -X POST -G --data-urlencode "script=RESPOND TYPE=command MSG=\"q2-offload: $*\"" \
        localhost:7125/printer/gcode/script 2>/dev/null || true
}

# Same, as a dialog in Mainsail and Fluidd (Klipper prompt protocol): for messages that
# ask the user to do something. One argument per paragraph, without double quotes or ;
notify_dialog() {
    local title="$1" line script
    shift
    echo "q2-offload: ${title}"
    printf '  %s\n' "$@"
    script="RESPOND TYPE=command MSG=\"action:prompt_begin q2-offload: ${title}\""
    for line in "$@"; do
        script+=$'\n'"RESPOND TYPE=command MSG=\"action:prompt_text ${line}\""
    done
    script+=$'\n'"RESPOND TYPE=command MSG=\"action:prompt_footer_button Close|RESPOND TYPE=command MSG=action:prompt_end\""
    script+=$'\n'"RESPOND TYPE=command MSG=\"action:prompt_show\""
    script+=$'\n'"RESPOND TYPE=command MSG=\"q2-offload: ${title} (details: logs/q2-offload-update.log)\""
    curl -s -o /dev/null -X POST -G --data-urlencode "script=${script}" \
        localhost:7125/printer/gcode/script 2>/dev/null || true
}

# kept_configs_lines: what to tell about the config files the update kept, one line each;
# nothing when it kept none
kept_configs_lines() {
    local f
    [ -s "$KEPT_CONFIGS" ] || return 0
    echo "These config files were kept as they are, because they were edited or copied by hand. The new version of each is next to it as .new:"
    while read -r f; do echo "${f#"${HOME}"/}"; done < "$KEPT_CONFIGS"
    echo "Compare each with its .new (Mainsail: Machine; Fluidd: Configuration). To take the new versions (yours are kept as .bak-DATE, Klipper restarts), when no print is running:"
    echo "ssh ${USER}@${HOST_IP:-HOST}"
    echo "cd ~/q2-offload && ./install.sh use-new"
}

# Same, at the end of an install or update in a terminal
kept_configs_report() {
    local lines
    lines="$(kept_configs_lines)"
    [ -n "$lines" ] || return 0
    printf '\n%sConfig files kept%s\n' "${C_WARN}" "${C_OFF}"
    printf '  %s\n' "${lines//$'\n'/$'\n'  }"
}

# use-new: replace each kept config file by its .new; the user's copy stays as .bak-<date>
use_new_configs() {
    local f stamp changed=0
    [ -s "$KEPT_CONFIGS" ] || { info "no config file waiting for its new version"; return 0; }
    stamp="$(date +%Y%m%d-%H%M%S)"
    while read -r f; do
        [ -e "${f}.new" ] || continue
        cp -p "$f" "${f}.bak-${stamp}"
        mv "${f}.new" "$f"
        chmod --reference="${f}.bak-${stamp}" "$f"
        manifest_set "$(sha256sum < "$f" | cut -d' ' -f1)" "$f"
        ok "${f#"${HOME}"/} (yours: ${f#"${HOME}"/}.bak-${stamp})"
        changed=1
    done < "$KEPT_CONFIGS"
    : > "$KEPT_CONFIGS"
    [ "$changed" = 1 ] || return 0
    in_ci && return 0
    curl -s -o /dev/null -X POST localhost:7125/printer/restart && info "Klipper restarting with the new config"
}

# Systemd/nginx/docker are skipped in CI containers
in_ci() { [ "${Q2_CI:-0}" = 1 ]; }

svc() { in_ci || sudo systemctl "$@"; }

# Moonraker's name for the update channel: "latest" follows its beta tags
moonraker_channel() { if [ "${UPDATE_CHANNEL:-stable}" = latest ]; then echo beta; else echo stable; fi; }

render() {
    sed -e "s#@HOME@#${HOME}#g" \
        -e "s#@USER@#${USER}#g" \
        -e "s#@PRINTER_IP@#${PRINTER_IP}#g" \
        -e "s#@HOST_IP@#${HOST_IP}#g" \
        -e "s#@Q2_ROOT@#${Q2_ROOT}#g" \
        -e "s#@ORCA_PROFILES_REF@#${ORCA_PROFILES_REF}#g" \
        -e "s#@PRINTER_USER@#${PRINTER_USER:-mks}#g" \
        -e "s#@Q2_ORIGIN@#${Q2_ORIGIN}#g" \
        -e "s#@FLUIDD_PORT@#${FLUIDD_PORT}#g" \
        -e "s#@MAINSAIL_PORT@#${MAINSAIL_PORT}#g" \
        -e "s#@Q2_CHANNEL@#$(moonraker_channel)#g" \
        "$1"
}

# Uncomment "#@NAME@" lines when component NAME is selected, drop them otherwise.
toggle() {
    local name
    local args=()
    for name in MAINSAIL FLUIDD SPOOLMAN AUTOPA PRINTGUARD; do
        if has "${name,,}"; then args+=(-e "s/^#@${name}@//"); else args+=(-e "/^#@${name}@/d"); fi
    done
    sed "${args[@]}"
}

manifest_set() {
    grep -v "  $2\$" "$MANIFEST" > "${MANIFEST}.tmp" || true
    echo "$1  $2" >> "${MANIFEST}.tmp"
    mv "${MANIFEST}.tmp" "$MANIFEST"
}

# install_config <rendered-content-file> <dest>: write a file we own, without clobbering
# local edits. A file changed since we installed it gets the new version as <dest>.new.
install_config() {
    local src="$1" dest="$2" old_sum cur_sum new_sum
    mkdir -p "$(dirname "$dest")" "$STATE_DIR"
    touch "$MANIFEST"
    # mktemp makes the rendered file 0600: a file cp creates would keep that mode
    chmod 644 "$src"
    new_sum="$(sha256sum < "$src" | cut -d' ' -f1)"
    if [ -e "$dest" ]; then
        cur_sum="$(sha256sum < "$dest" | cut -d' ' -f1)"
        old_sum="$(awk -v f="$dest" '$2 == f {print $1}' "$MANIFEST")"
        if [ "$cur_sum" = "$new_sum" ]; then
            manifest_set "$new_sum" "$dest"
            return 0
        fi
        if [ -n "$old_sum" ] && [ "$cur_sum" != "$old_sum" ]; then
            rm -f "${dest}.new"
            cp "$src" "${dest}.new"
            warn "kept your edited ${dest#"${HOME}"/}; new version saved as ${dest#"${HOME}"/}.new"
            # printer.cfg holds the calibrations: it is never replaced, its .new is for reference
            [ "$dest" = "${CFG}/printer.cfg" ] || grep -qxF "$dest" "$KEPT_CONFIGS" 2>/dev/null \
                || echo "$dest" >> "$KEPT_CONFIGS"
            return 0
        fi
        if [ -z "$old_sum" ]; then
            cp "$dest" "${dest}.pre-q2-offload"
            warn "existing ${dest#"${HOME}"/} saved as .pre-q2-offload"
        fi
    fi
    cp "$src" "$dest"
    manifest_set "$new_sum" "$dest"
}

host_packages() {
    local pkgs=(git curl unzip socat python3 python3-venv python3-dev build-essential libffi-dev
                libncurses-dev zlib1g-dev)
    { has mainsail || has fluidd || has autopa; } && pkgs+=(nginx)
    info "Installing system packages"
    sudo apt-get update -qq
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" >/dev/null
    if { has spoolman || has detect; } && ! in_ci && ! command -v docker >/dev/null; then
        info "Installing Docker (Spoolman / failure detection)"
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker.io >/dev/null
        svc enable --now docker
    fi
}

host_dirs() {
    mkdir -p "${DATA}"/{config,logs,gcodes,systemd,comms,scripts/plr,autopa/captures}
}

host_klipper() {
    "${Q2_ROOT}/scripts/prepare-klipper.sh" "${HOME}/klipper"
    if [ ! -x "${KLIPPY_ENV}/bin/python" ]; then
        info "Creating the Klipper Python environment"
        python3 -m venv "$KLIPPY_ENV"
    fi
    "${KLIPPY_ENV}/bin/pip" install -q --upgrade pip
    # numpy: input shaper + autopa; scipy: load cell continuous tare filter
    "${KLIPPY_ENV}/bin/pip" install -q -r "${HOME}/klipper/scripts/klippy-requirements.txt" numpy scipy
    # The C helper is normally built on first start; build it now so errors show up here
    "${KLIPPY_ENV}/bin/python" -c "import sys; sys.path.insert(0, '${HOME}/klipper/klippy'); import chelper; chelper.get_ffi()"
    ok "Klipper $(git -C "${HOME}/klipper" describe --tags --always)"
}

host_extensions() {
    local tmp
    checkout_ref "$TIMELAPSE_REPO" "$TIMELAPSE_REF" "${HOME}/moonraker-timelapse"
    checkout_ref "$MAINSAIL_CONFIG_REPO" "$MAINSAIL_CONFIG_REF" "${HOME}/mainsail-config"
    ln -sfn "${HOME}/moonraker-timelapse/component/timelapse.py" "${HOME}/moonraker/moonraker/components/timelapse.py"
    ln -sfn "${HOME}/moonraker-timelapse/klipper_macro/timelapse.cfg" "${CFG}/timelapse.cfg"
    ln -sfn "${HOME}/mainsail-config/mainsail.cfg" "${CFG}/mainsail.cfg"
    tmp="$(mktemp)"
    download "https://raw.githubusercontent.com/dw-0/kiauh/${KIAUH_REF}/kiauh/extensions/gcode_shell_cmd/assets/gcode_shell_command.py" "$tmp"
    install -m 644 "$tmp" "${HOME}/klipper/klippy/extras/gcode_shell_command.py"
    rm -f "$tmp"
    install -m 644 "${Q2_ROOT}/host/extras/qidi_box_compat.py" "${HOME}/klipper/klippy/extras/qidi_box_compat.py"
    host_calibration
    ok "timelapse, mainsail-config, gcode_shell_command, qidi_box_compat, q2_calibration"
}

# Pressure advance calibration of spools created from an NFC tag (q2_pa_calibrate.cfg): the
# Moonraker component reads and writes Spoolman, so it needs Spoolman and the Box
host_calibration() {
    ln -sfn "${Q2_ROOT}/host/components/q2_calibration.py" "${HOME}/moonraker/moonraker/components/q2_calibration.py"
    local conf="${CFG}/moonraker.conf"
    [ -f "$conf" ] || return 0
    if has spoolman && has_box; then
        grep -q '^\[q2_calibration\]' "$conf" && return 0
        printf '\n# q2-offload: pressure advance calibration of spools created from an NFC tag\n[q2_calibration]\n' >> "$conf"
    else
        grep -q '^\[q2_calibration\]' "$conf" || return 0
        drop_section "$conf" q2_calibration
    fi
    mkdir -p "$STATE_DIR" && touch "${STATE_DIR}/moonraker-changed"
}

host_moonraker() {
    local tmp
    checkout_ref "$MOONRAKER_REPO" "$MOONRAKER_REF" "${HOME}/moonraker"
    tmp="$(mktemp)"
    render "${Q2_ROOT}/host/moonraker.conf" | toggle > "$tmp"
    # moonraker.conf is the user's after the first install: never overwritten
    [ -e "${CFG}/moonraker.conf" ] || cp "$tmp" "${CFG}/moonraker.conf"
    rm -f "$tmp"
    # A component selected after the first install still needs its Moonraker section
    if has spoolman && ! grep -q '^\[spoolman\]' "${CFG}/moonraker.conf"; then
        printf '\n[spoolman]\nserver: http://localhost:7912\nsync_rate: 5\n' >> "${CFG}/moonraker.conf"
    fi
    moonraker_conf_migrate
    info "Installing Moonraker"
    local args=(-f -s)
    in_ci && args+=(-z -x)
    "${HOME}/moonraker/scripts/install-moonraker.sh" "${args[@]}" >/dev/null
    moonraker_asvc
    ok "Moonraker $(git -C "${HOME}/moonraker" describe --tags --always)"
}

# Unattended update, user phase: no sudo available, so only the checkout and Python deps
# (system packages are handled by moonraker_sysdeps in the root phase)
host_moonraker_update() {
    local before after
    before="$(git -C "${HOME}/moonraker" rev-parse HEAD 2>/dev/null || true)"
    checkout_ref "$MOONRAKER_REPO" "$MOONRAKER_REF" "${HOME}/moonraker"
    after="$(git -C "${HOME}/moonraker" rev-parse HEAD)"
    if [ "$before" != "$after" ]; then
        "${HOME}/moonraker-env/bin/pip" install -q -r "${HOME}/moonraker/scripts/moonraker-requirements.txt" \
            -r "${HOME}/moonraker/scripts/moonraker-speedups.txt"
        touch "${STATE_DIR}/moonraker-changed"
    fi
    moonraker_conf_migrate
    moonraker_asvc
    ok "Moonraker $(git -C "${HOME}/moonraker" describe --tags --always)"
}

moonraker_sysdeps() {
    local pkgs
    pkgs="$(python3 -c 'import json,sys; print(" ".join(p for p in json.load(open(sys.argv[1]))["debian"] if ";" not in p))' \
        "${HOME}/moonraker/scripts/system-dependencies.json")"
    # shellcheck disable=SC2086
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs >/dev/null
}

# Moonraker restarts the services listed in managed_services after updating a repo: the
# q2-offload entry triggers q2-offload.service, which runs "install.sh update".
moonraker_conf_migrate() {
    python3 - "${CFG}/moonraker.conf" "${DATA}/comms/klippy.sock" "$(moonraker_channel)" \
        "${STATE_DIR}/moonraker-changed" "${PRINTER_IP}" <<'EOF'
import os, re, sys
path, klippy_sock, channel, changed_flag, printer_ip = sys.argv[1:6]
s = open(path).read()
# Camera through the host's nginx (/webcam/) instead of the printer's address, which browsers
# elsewhere may not reach. Only the URLs the installer wrote (this printer's IP) are changed.
m = re.search(r'^\[webcam q2\]\n((?:[^\[\n].*\n|\n)*)', s, re.M)
if m and printer_ip:
    body = re.sub(r'^((?:stream|snapshot)_url\s*:\s*)http://' + re.escape(printer_ip) + r'(/webcam/)',
                  r'\1\2', m.group(1), flags=re.M)
    if body != m.group(1):
        s = s[:m.start(1)] + body + s[m.end(1):]
        open(path, 'w').write(s)
        os.makedirs(os.path.dirname(changed_flag), exist_ok=True)
        open(changed_flag, 'w').close()
# Without it Moonraker waits on /tmp/klippy_uds and never sees Klipper (configs from older installs)
srv = re.search(r'^\[server\]\n', s, re.M)
if srv and not re.search(r'^klippy_uds_address\s*:', s, re.M):
    s = s[:srv.end()] + 'klippy_uds_address: %s\n' % klippy_sock + s[srv.end():]
    open(path, 'w').write(s)
m = re.search(r'^\[update_manager q2-offload\]\n((?:[^\[\n].*\n|\n)*)', s, re.M)
if m and 'managed_services' not in m.group(1):
    body = re.sub(r'^is_system_service:.*\n', '', m.group(1), flags=re.M)
    body = body.rstrip('\n') + '\nmanaged_services: q2-offload\n\n'
    s = s[:m.start(1)] + body + s[m.end(1):]
    open(path, 'w').write(s)
# Update channel chosen in the installer (settings.env): Moonraker reads it at start
m = re.search(r'^\[update_manager q2-offload\]\n((?:[^\[\n].*\n|\n)*)', s, re.M)
if m:
    body = m.group(1)
    if re.search(r'^channel\s*:', body, re.M):
        new = re.sub(r'^channel\s*:.*$', 'channel: ' + channel, body, count=1, flags=re.M)
    else:
        new = 'channel: %s\n' % channel + body
    if new != body:
        s = s[:m.start(1)] + new + s[m.end(1):]
        open(path, 'w').write(s)
        os.makedirs(os.path.dirname(changed_flag), exist_ok=True)
        open(changed_flag, 'w').close()
EOF
}

moonraker_asvc() {
    local asvc="${DATA}/moonraker.asvc"
    # Moonraker creates it from this default list on first start; do the same, then add ours
    [ -f "$asvc" ] || cp "${HOME}/moonraker/moonraker/assets/default_allowed_services" "$asvc"
    grep -qx q2-offload "$asvc" || echo q2-offload >> "$asvc"
}

# Drop a whole [section] from an ini-style file (Happy Hare re-adds its update_manager entry)
drop_section() {
    python3 - "$1" "$2" <<'EOF'
import re, sys
path, section = sys.argv[1], sys.argv[2]
out, skip = [], False
for line in open(path).read().split('\n'):
    m = re.match(r'^\[([^\]]+)\]', line)
    if m:
        skip = m.group(1).strip() == section
    if not skip:
        out.append(line)
open(path, 'w').write('\n'.join(out))
EOF
}

host_happy_hare() {
    if ! has_box; then
        # Moonraker would fail on Happy Hare's component without Happy Hare's Klipper config
        [ -f "${CFG}/moonraker.conf" ] && grep -q '^\[mmu_server\]' "${CFG}/moonraker.conf" \
            && drop_section "${CFG}/moonraker.conf" mmu_server && mkdir -p "$STATE_DIR" && touch "${STATE_DIR}/moonraker-changed"
        info "No Qidi Box: Happy Hare not used"
        return 0
    fi
    local hh="${HOME}/Happy-Hare"
    checkout_ref "$HAPPY_HARE_REPO" "$HAPPY_HARE_REF" "$hh"
    apply_patches "$hh" "${Q2_ROOT}/patches/happy-hare" q2-offload
    # Happy Hare refuses a config made for another major.minor: take the checkout's own version
    local version
    version="$(sed -n 's/^VERSION = "\([^"]*\)".*/\1/p' "${hh}/extras/mmu/mmu_constants.py")"
    [ -n "$version" ] || die "could not read the Happy Hare version from ${hh}/extras/mmu/mmu_constants.py"
    render "${Q2_ROOT}/config/happy-hare/mmu_config" \
        | sed "s#@HAPPY_HARE_VERSION@#${version}#" > "${hh}/.mmu_config"
    info "Installing Happy Hare (Qidi Box profile)"
    (cd "$hh" && ./install.sh -z -s -y) > "${STATE_DIR}/happy-hare-install.log" 2>&1 \
        || { tail -20 "${STATE_DIR}/happy-hare-install.log"; die "Happy Hare install failed (log: ${STATE_DIR}/happy-hare-install.log)"; }
    python3 "${Q2_ROOT}/scripts/apply-overrides.py" "${Q2_ROOT}/config/happy-hare/overrides.cfg" \
        "${CFG}/mmu/base" --home "$HOME"
    drop_section "${CFG}/moonraker.conf" "update_manager happy-hare"
    ok "Happy Hare $(git -C "$hh" describe --tags --always 2>/dev/null || git -C "$hh" rev-parse --short HEAD)"
}

host_config() {
    local f tmp
    mkdir -p "$STATE_DIR"
    : > "$KEPT_CONFIGS"
    tmp="$(mktemp)"
    for f in "${Q2_ROOT}"/config/klipper/*.cfg; do
        render "$f" | toggle > "$tmp"
        [ "$(basename "$f")" = printer.cfg ] && { printer_cfg_box_mode "$tmp" || true; }
        if [ "$(basename "$f")" = printer.cfg ]; then
            # printer.cfg carries the SAVE_CONFIG calibrations: only written on first install
            [ -e "${CFG}/printer.cfg" ] && [ -z "$(awk -v f="${CFG}/printer.cfg" '$2 == f' "$MANIFEST" 2>/dev/null)" ] \
                && { warn "keeping your existing printer.cfg"; continue; }
        fi
        install_config "$tmp" "${CFG}/$(basename "$f")"
    done
    # A printer.cfg kept as is (edited, or there before q2-offload) still gets the Box
    # includes switched to match --box / --no-box
    if [ -e "${CFG}/printer.cfg" ] && printer_cfg_box_mode "${CFG}/printer.cfg"; then
        warn "printer.cfg: Box includes switched $(has_box && echo on || echo off) in your existing file"
    fi
    for f in "${Q2_ROOT}"/config/plr/*.sh "${Q2_ROOT}"/config/plr/*.py; do
        render "$f" > "$tmp"
        install_config "$tmp" "${DATA}/scripts/plr/$(basename "$f")"
        chmod +x "${DATA}/scripts/plr/$(basename "$f")"
    done
    # Single variables file shared by the Qidi macros and Happy Hare (which checks mmu__revision)
    # Bowden length of the stock Box-to-toolhead tube, so loading works before MMU_CALIBRATE_BOWDEN
    [ -e "${CFG}/saved_variables.cfg" ] || printf '%s\n' '[Variables]' 'mmu__revision = 0' \
        "mmu_unit0_bowden_home = 'mmu_shared_exit'" \
        "mmu_unit0_bowden_lengths = [${BOX_BOWDEN_LENGTH}, ${BOX_BOWDEN_LENGTH}, ${BOX_BOWDEN_LENGTH}, ${BOX_BOWDEN_LENGTH}]" \
        > "${CFG}/saved_variables.cfg"
    if has mainsail; then
        mkdir -p "${CFG}/.theme"
        python3 "${Q2_ROOT}/scripts/navi.py" "$COMPONENTS" "$HOST_IP" "$(web_port)" "$(has_box && echo box || echo nobox)" > "$tmp"
        install_config "$tmp" "${CFG}/.theme/navi.json"
    fi
    rm -f "$tmp"
    ok "Klipper configuration in ${CFG}"
}

host_autopa() {
    has autopa || return 0
    checkout_ref "$AUTOPA_REPO" "$AUTOPA_REF" "${HOME}/autopa"
    KLIPPER="${HOME}/klipper" KLIPPER_ENV="$KLIPPY_ENV" CONFIG_DIR="$CFG" \
        "${HOME}/autopa/install.sh" --no-nginx --no-moonraker < /dev/null > /dev/null
    ok "autopa"
}

web_client() {
    local name="$1" repo="$2" version="$3" tmp
    tmp="$(mktemp -d)"
    download "https://github.com/${repo}/releases/download/${version}/${name}.zip" "${tmp}/${name}.zip"
    rm -rf "${HOME:?}/${name}.new" && mkdir -p "${HOME}/${name}.new"
    unzip -q "${tmp}/${name}.zip" -d "${HOME}/${name}.new"
    # Keep Mainsail's config.json across updates
    [ -f "${HOME}/${name}/config.json" ] && cp "${HOME}/${name}/config.json" "${HOME}/${name}.new/"
    rm -rf "${HOME:?}/${name}" && mv "${HOME}/${name}.new" "${HOME}/${name}"
    rm -rf "$tmp"
    ok "${name} ${version}"
}

host_web_clients() {
    if has mainsail; then web_client mainsail mainsail-crew/mainsail "$MAINSAIL_VERSION"; fi
    if has fluidd; then web_client fluidd fluidd-core/fluidd "$FLUIDD_VERSION"; fi
    host_pages
}

# The Box drying and failure detection pages and their shared assets, served by nginx at
# /box/, /detect/ and /q2-assets/ (the copies keep them working if the repo moves)
host_pages() {
    { has mainsail || has fluidd; } || return 0
    local page
    for page in assets box detect; do
        rm -rf "${DATA}/web/${page}.new"
        [ "$page" != detect ] || has detect || { rm -rf "${DATA}/web/detect"; continue; }
        [ "$page" != box ] || has_box || { rm -rf "${DATA}/web/box"; continue; }
        mkdir -p "${DATA}/web"
        cp -r "${Q2_ROOT}/web/${page}" "${DATA}/web/${page}.new"
        rm -rf "${DATA:?}/web/${page}" && mv "${DATA}/web/${page}.new" "${DATA}/web/${page}"
    done
    ok "pages$(has_box && echo ' /box/')$(has detect && echo ' /detect/')"
}

host_web() {
    host_web_clients
    host_nginx
}

host_nginx() {
    { has mainsail || has fluidd || has autopa; } || return 0
    in_ci && return 0
    local tmp
    tmp="$(mktemp)"
    render "${Q2_ROOT}/host/nginx/q2-offload.conf" > "$tmp"
    # Only the servers of the installed clients are kept; with neither client the one on
    # port 80 stays so autopa is still served. The server on port 80, or else the only one
    # left, is the default server.
    python3 - "$tmp" "$COMPONENTS" <<'EOF'
import re, sys
p, components = sys.argv[1], sys.argv[2].split(',')
head, *servers = open(p).read().split('\nserver {')
kept = [b for b in servers if any('/%s;' % c in b for c in components)] \
    or [b for b in servers if 'listen 80;' in b]
default = next((b for b in kept if 'listen 80;' in b), kept[0])
kept = [re.sub(r'listen (\d+);', r'listen \1 default_server;', b, count=1) if b is default else b
        for b in kept]
open(p, 'w').write(head + ''.join('\nserver {' + b for b in kept))
EOF
    sudo install -m 644 "$tmp" "$NGINX_SITE"
    render "${Q2_ROOT}/host/nginx/q2-offload-common.conf" > "$tmp"
    sudo install -m 644 "$tmp" /etc/nginx/q2-offload-common.conf
    rm -f "$tmp"
    sudo ln -sfn "$NGINX_SITE" /etc/nginx/sites-enabled/q2-offload
    sudo rm -f /etc/nginx/sites-enabled/default
    sudo nginx -t -q || die "nginx configuration test failed"
    svc enable nginx
    svc reload nginx || svc restart nginx
    # nginx (www-data) must be able to read the web clients and autopa in $HOME
    chmod o+x "$HOME"
    ok "nginx: Mainsail :${MAINSAIL_PORT}, Fluidd :${FLUIDD_PORT}"
}

host_spoolman() {
    has spoolman || return 0
    in_ci && return 0
    mkdir -p "${HOME}/spoolman-data"
    # The image runs as uid 1000 unless told otherwise: the data dir belongs to this user.
    # $USER, not id -u: the unattended update runs this as root, and Spoolman refuses PUID 0.
    local want uid gid
    uid="$(id -u "$USER")"; gid="$(id -g "$USER")"
    want="ghcr.io/donkie/spoolman:${SPOOLMAN_VERSION#v} PUID=${uid}"
    if sudo docker inspect spoolman >/dev/null 2>&1; then
        [ "$(sudo docker inspect -f '{{.Config.Image}} {{range .Config.Env}}{{if eq (index (split . "=") 0) "PUID"}}{{.}}{{end}}{{end}}' spoolman)" = "$want" ] \
            && { ok "Spoolman ${SPOOLMAN_VERSION}"; return 0; }
        sudo docker rm -f spoolman >/dev/null
    fi
    sudo docker run -d --name spoolman --restart unless-stopped -p 7912:8000 \
        -e TZ="$(cat /etc/timezone 2>/dev/null || echo UTC)" -e PUID="$uid" -e PGID="$gid" \
        -v "${HOME}/spoolman-data:/home/app/.local/share/spoolman" \
        "ghcr.io/donkie/spoolman:${SPOOLMAN_VERSION#v}" >/dev/null
    ok "Spoolman ${SPOOLMAN_VERSION} on :7912"
}

# Failure detection (detect/): the q2-detect service runs from this repo in its own venv,
# Obico's ML API beside it in Docker
host_detect() {
    host_detect_env
    if has detect; then in_ci || host_obico_ml_api; else host_drop_obico_ml_api; fi
}

# User part: the venv (the unattended update's user phase runs this)
host_detect_env() {
    has detect || return 0
    local env="${HOME}/q2-detect-env" stamp
    [ -x "${env}/bin/python" ] || python3 -m venv "$env"
    stamp="$(sha256sum "${Q2_ROOT}/detect/requirements.txt" | cut -c1-16)"
    if [ "$(cat "${env}/.q2-requirements" 2>/dev/null)" != "$stamp" ]; then
        "${env}/bin/pip" install -q --upgrade pip
        "${env}/bin/pip" install -q -r "${Q2_ROOT}/detect/requirements.txt"
        echo "$stamp" > "${env}/.q2-requirements"
    fi
    mkdir -p "${DATA}/detect"
    ok "failure detection service (q2-detect)"
}

# Root part: Obico's ML API container. On the Intel GPU when the host has one (q2-offload's
# OpenVINO build of the same commit), else on one CPU core (Obico's image); back to the CPU when
# the GPU build cannot be downloaded or does not answer
host_obico_ml_api() {
    local node
    if node="$(intel_render_node)"; then
        if ml_api_start "$(obico_ml_api_intel_image)" --device "$node" -v q2-openvino-cache:/ov-cache; then
            ml_api_prune
            ok "Obico ML API on the Intel GPU (${node})"
            return 0
        fi
        warn "Obico ML API did not start on the Intel GPU (${node}): running it on the CPU"
    fi
    ml_api_start "$(obico_ml_api_image)" || die "Obico ML API did not start: see sudo docker logs obico-ml-api"
    ml_api_prune
    ok "Obico ML API (CPU)"
}

# intel_render_node: the render node of an Intel GPU, on an x86_64 host that has one
intel_render_node() {
    local d
    [ "$(uname -m)" = x86_64 ] || return 1
    for d in /sys/class/drm/renderD*; do
        [ "$(cat "${d}/device/vendor" 2>/dev/null)" = 0x8086 ] && { echo "/dev/dri/${d##*/}"; return 0; }
    done
    return 1
}

# ml_api_start <image> [docker run args...]: run the obico-ml-api container on that image and wait
# until the model answers. The running container is only replaced once the image is downloaded,
# and only when its image or arguments changed
ml_api_start() {
    local image="$1" cpu spec deadline
    shift
    # Host network bound to localhost: only q2-detect calls it, and it fetches the frames from
    # q2-detect at 127.0.0.1:7130. One CPU core at the lowest weight, never ahead of Klipper. A CPU
    # quota (--cpus 1) instead leaves ONNX Runtime's threads waiting on each other: 3x the CPU time
    cpu=$(( $(nproc) - 1 ))
    spec="$(echo "$image $* ${cpu}" | sha256sum | cut -c1-16)"
    if ! sudo docker image inspect "$image" >/dev/null 2>&1; then
        info "Downloading Obico's ML API image (${image##*/})"
        pull_image "$image" sudo || return 1
    fi
    if [ "$(sudo docker inspect -f '{{index .Config.Labels "q2.spec"}}' obico-ml-api 2>/dev/null)" != "$spec" ]; then
        sudo docker rm -f obico-ml-api >/dev/null 2>&1 || true
        sudo docker run -d --name obico-ml-api --label "q2.spec=${spec}" --restart unless-stopped \
            --network host --cpuset-cpus "$cpu" --cpu-shares 256 --memory 1500m "$@" "$image" \
            gunicorn --bind 127.0.0.1:3333 --workers 1 --timeout 300 wsgi >/dev/null
    fi
    # The model loads when the worker starts; on the first start OpenVINO compiles it for the GPU
    deadline=$((SECONDS + 240))
    while [ "$SECONDS" -lt "$deadline" ]; do
        curl -sf -m 3 localhost:3333/hc/ >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

# ml_api_prune: remove the ML API images the container does not run (all of them without it)
ml_api_prune() {
    local keep id
    keep="$(sudo docker inspect -f '{{.Image}}' obico-ml-api 2>/dev/null || true)"
    for id in $(sudo docker images -q --no-trunc "$OBICO_ML_API_IMAGE") \
              $(sudo docker images -q --no-trunc "$OBICO_ML_API_INTEL_IMAGE"); do
        [ "$id" = "$keep" ] || sudo docker rmi -f "$id" >/dev/null 2>&1 || true
    done
}

host_drop_obico_ml_api() {
    in_ci && return 0
    command -v docker >/dev/null && sudo docker inspect obico-ml-api >/dev/null 2>&1 || return 0
    sudo docker rm -f obico-ml-api >/dev/null
    ml_api_prune
    sudo docker volume rm q2-openvino-cache >/dev/null 2>&1 || true
    ok "Obico ML API removed (failure detection not selected)"
}

# PrintGuard was the failure detection before detect/: its container and images go (an image
# another container still uses stays), /srv/printguard stays
host_retire_printguard() {
    local image
    in_ci && return 0
    command -v docker >/dev/null || return 0
    if sudo docker inspect printguard >/dev/null 2>&1; then
        sudo docker rm -f printguard >/dev/null
        warn "PrintGuard removed: failure detection is now the page /detect/ (its data stays in /srv/printguard)"
    fi
    for image in $(sudo docker images --format '{{.Repository}}:{{.Tag}}' ghcr.io/oliverbravery/printguard); do
        [ -z "$(sudo docker ps -aq --filter "ancestor=${image}")" ] || continue
        sudo docker rmi "$image" >/dev/null 2>&1 && ok "PrintGuard image ${image##*:} removed"
    done
    return 0
}

host_services() {
    in_ci && return 0
    local tmp
    tmp="$(mktemp)"
    render "${Q2_ROOT}/host/systemd/klipper.env" > "${DATA}/systemd/klipper.env"
    [ "$(id -u)" = 0 ] && chown "${USER}:" "${DATA}/systemd/klipper.env"
    render "${Q2_ROOT}/host/systemd/klipper.service" > "$tmp"
    sudo install -m 644 "$tmp" /etc/systemd/system/klipper.service
    render "${Q2_ROOT}/host/systemd/q2-serial-bridge@.service" > "$tmp"
    sudo install -m 644 "$tmp" /etc/systemd/system/q2-serial-bridge@.service
    render "${Q2_ROOT}/host/systemd/q2-offload.service" > "$tmp"
    sudo install -m 644 "$tmp" /etc/systemd/system/q2-offload.service
    for unit in q2-link-watch.service q2-spool-presets.service q2-spool-presets.timer; do
        render "${Q2_ROOT}/host/systemd/${unit}" > "$tmp"
        sudo install -m 644 "$tmp" "/etc/systemd/system/${unit}"
    done
    if has detect; then
        render "${Q2_ROOT}/host/systemd/q2-detect.service" > "$tmp"
        sudo install -m 644 "$tmp" /etc/systemd/system/q2-detect.service
    elif [ -e /etc/systemd/system/q2-detect.service ]; then
        sudo systemctl disable -q --now q2-detect || true
        sudo rm -f /etc/systemd/system/q2-detect.service
    fi
    rm -f "$tmp"
    sudo systemctl daemon-reload
    # shellcheck disable=SC2046  # one word per unit
    sudo systemctl enable -q klipper $(bridge_units)
    has_box || sudo systemctl disable -q --now q2-serial-bridge@mmu:7003 2>/dev/null || true
    # Started with Klipper (host_start): during a first install the printer is still on stock
    sudo systemctl enable -q q2-link-watch
    if has spoolman; then
        sudo systemctl enable -q --now q2-spool-presets.timer
    else
        sudo systemctl disable -q --now q2-spool-presets.timer || true
    fi
    has detect && sudo systemctl enable -q q2-detect
    ok "systemd units (klipper, q2-serial-bridge@main/thr$(has_box && echo /mmu))"
}

host_start() {
    info "Starting the serial bridges, Klipper and Moonraker on this host"
    # shellcheck disable=SC2046  # one word per unit
    sudo systemctl restart $(bridge_units)
    sleep 2
    sudo systemctl restart klipper moonraker
    has detect && sudo systemctl restart q2-detect
    sudo systemctl restart q2-link-watch
    return 0
}

# Fetch the firmware matching this Klipper + patch series from the q2-offload releases,
# or build it locally with --build-firmware.
host_firmware() {
    local id dir
    id="$(firmware_id)"
    dir="${STATE_DIR}/firmware/${id}"
    if [ -s "${dir}/q2-main.bin" ] && (cd "$dir" && sha256sum -c --quiet SHA256SUMS); then
        export FIRMWARE_DIR="$dir"; return 0
    fi
    mkdir -p "$dir"
    if [ "${BUILD_FIRMWARE:-0}" = 1 ]; then
        info "Building firmware ${id} locally"
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gcc-arm-none-eabi libnewlib-arm-none-eabi >/dev/null
        "${Q2_ROOT}/scripts/prepare-klipper.sh" "${STATE_DIR}/klipper-build"
        "${Q2_ROOT}/scripts/build-firmware.sh" "${STATE_DIR}/klipper-build" "$dir"
    else
        info "Downloading firmware ${id}"
        local base="https://github.com/${Q2_GITHUB_REPO}/releases/download/fw-${id}"
        for f in SHA256SUMS BUILD_INFO q2-main.bin q2-thr.bin q2-box.bin q2-main.dict q2-thr.dict q2-box.dict; do
            download "${base}/${f}" "${dir}/${f}" \
                || die "firmware fw-${id} is not published (yet). Re-run with --build-firmware to build it here."
        done
    fi
    (cd "$dir" && sha256sum -c --quiet SHA256SUMS) || die "firmware checksum mismatch in ${dir}"
    local m mcu
    for m in main:stm32f407xx thr:stm32f103xe box:stm32f401xc; do
        mcu="${m#*:}"; m="${m%%:*}"
        grep -Eq "\"MCU\": *\"${mcu}\"" "${dir}/q2-${m}.dict" || die "q2-${m} is not built for ${mcu}"
    done
    export FIRMWARE_DIR="$dir"
    ok "firmware ${id}"
}

host_install_all() {
    host_packages
    host_dirs
    if [ "${KEEP_KLIPPER:-0}" = 1 ]; then info "Klipper kept at its current version"; else host_klipper; fi
    host_moonraker
    host_extensions
    host_config
    host_happy_hare
    host_autopa
    host_web
    host_spoolman
    host_retire_printguard
    host_detect
    host_services
    host_system_updates
}

# Default title and dashboard layout of Mainsail and Fluidd (config/ui/<client>.json), stored
# in Moonraker's database where the clients keep their settings. Only keys the user has not
# set yet are written, so later changes made in the UI are kept.
host_ui_defaults() {
    in_ci && return 0
    local client
    for client in mainsail fluidd; do
        has "$client" || continue
        python3 - "${Q2_ROOT}/config/ui/${client}.json" "$client" <<'PY' || warn "${client}: default layout not applied"
import json, sys, urllib.error, urllib.request
path, ns = sys.argv[1], sys.argv[2]
base = "http://localhost:7125/server/database/item"
for key, value in json.load(open(path)).items():
    try:
        urllib.request.urlopen("%s?namespace=%s&key=%s" % (base, ns, key), timeout=5)
        continue  # already set by the user
    except urllib.error.HTTPError as e:
        if e.code != 404:
            raise
    body = json.dumps({"namespace": ns, "key": key, "value": value}).encode()
    req = urllib.request.Request(base, data=body, headers={"Content-Type": "application/json"})
    urllib.request.urlopen(req, timeout=5)
PY
    done
    ok "Mainsail/Fluidd: title Qidi Q2 and dashboard layout (where not set yet)"
}
