#!/usr/bin/env bash
# Check out the pinned Happy Hare and apply the q2-offload patch series (as install.sh does).
# Usage: scripts/prepare-happy-hare.sh <happy-hare-dir>
set -Eeuo pipefail
. "$(dirname "$0")/lib.sh"

dir="${1:?usage: $0 <happy-hare-dir>}"
info "Happy Hare ${HAPPY_HARE_REF:0:9} -> ${dir}"
checkout_ref "$HAPPY_HARE_REPO" "$HAPPY_HARE_REF" "$dir"
apply_patches "$dir" "${Q2_ROOT}/patches/happy-hare" q2-offload
