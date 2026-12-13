# shellcheck shell=bash
# Host operating system settings for printing. Source after host.sh.

NEEDRESTART_CONF=/etc/needrestart/conf.d/q2-offload.conf

# Automatic OS updates (unattended-upgrades) stay on, but needrestart, which they run, must not
# restart Klipper, Moonraker or the q2-* services: a restart ends the print (issue #60).
# Written even without needrestart, so a later install of it picks this up. Idempotent.
host_system_updates() {
    local src="${Q2_ROOT}/host/needrestart/q2-offload.conf"
    if ! cmp -s "$src" "$NEEDRESTART_CONF" 2>/dev/null; then
        sudo install -D -m 644 "$src" "$NEEDRESTART_CONF"
    fi
    ok "automatic OS updates never restart the printer services (${NEEDRESTART_CONF})"
}
