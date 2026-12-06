#!/usr/bin/env bash
# scripts/tag-release.sh against a scratch origin: every stable version gets its own commit,
# no v* tag shares a commit with another tag, and Moonraker's update manager
# (tests/release/moonraker_upstream.py) offers each new version on its channel.
# Usage: tests/release/test_tag_release.sh
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TAG="${ROOT}/scripts/tag-release.sh"
UPSTREAM="${ROOT}/tests/release/moonraker_upstream.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
CLOCK=1700000000

fail() { echo "FAIL: $*" >&2; exit 1; }
tick() { CLOCK=$((CLOCK + 60)); export GIT_COMMITTER_DATE="@${CLOCK} +0000" GIT_AUTHOR_DATE="@${CLOCK} +0000"; }
commit() { tick; git -C "$WORK/dev" commit -q --allow-empty -m "$1"; git -C "$WORK/dev" push -q origin HEAD:main; }
run() { tick; (cd "$WORK/dev" && "$TAG" "$@"); }
sha() { git -C "$WORK/dev" rev-parse "$1^{commit}"; }
offered() { git -C "$WORK/user" fetch -q --tags origin; python3 "$UPSTREAM" "$WORK/user" "$1"; }
expect() { [ "$2" = "$3" ] || fail "$1: expected '$3', got '$2'"; echo "ok $1"; }

git init -q --bare -b main "$WORK/origin.git"
git clone -q "$WORK/origin.git" "$WORK/dev" 2>/dev/null
commit "first"
day="v$(date -u +%Y.%m.%d)"

# A version passes CI, then is promoted while it is still the tip of main
run beta >/dev/null
expect "beta tag" "$(git -C "$WORK/dev" tag --points-at HEAD)" "${day}-beta.1"
git clone -q "$WORK/origin.git" "$WORK/user"
run stable >/dev/null
git -C "$WORK/dev" fetch -q --tags origin main
release="$(sha "$day")"
expect "release commit parent" "$(sha "${release}^")" "$(sha "${day}-beta.1")"
expect "release commit has the beta's files" "$(git -C "$WORK/dev" rev-parse "${release}^{tree}")" \
    "$(git -C "$WORK/dev" rev-parse "${day}-beta.1^{tree}")"
expect "main fast-forwarded to the release commit" "$(sha origin/main)" "$release"
expect "stable offered from the beta" "$(offered stable)" "$day"
expect "promoting again is a no-op" "$(run stable)" "${day}-beta.1 is already stable as ${day}"
expect "no beta tag on a release commit" "$(run beta "$release")" "${release} is already ${day}"

# The user updates, a new beta comes, main moves on before the promotion
git -C "$WORK/user" reset -q --hard "$day"
git -C "$WORK/dev" merge -q --ff-only origin/main
commit "second"
run beta >/dev/null
commit "third, not tested on a printer"
expect "beta channel offers the new beta" "$(offered beta)" "${day}-beta.2"
expect "stable channel stays on the installed version" "$(offered stable)" "$day"
run stable "${day}-beta.2" >/dev/null
git -C "$WORK/dev" fetch -q --tags origin main
expect "second stable of the day" "$(sha "${day}.1^")" "$(sha "${day}-beta.2")"
expect "main merges the release commit" "$(git -C "$WORK/dev" rev-list --parents -1 origin/main | wc -w | tr -d ' ')" 3
expect "main keeps its newest files" "$(git -C "$WORK/dev" rev-parse "origin/main^{tree}")" \
    "$(git -C "$WORK/dev" rev-parse "origin/main^1^{tree}")"
expect "stable offered from the previous stable" "$(offered stable)" "${day}.1"
git -C "$WORK/user" reset -q --hard "${day}.1"
expect "beta channel stays on the installed stable" "$(offered beta)" "${day}.1"

# A tag that would share a commit with a v* tag is refused
git -C "$WORK/dev" tag "fw-test" "${day}-beta.2"
if (cd "$WORK/dev" && "$ROOT/scripts/check-tags.sh") 2>/dev/null; then fail "shared commit not detected"; fi
echo "ok shared commit detected"
git -C "$WORK/dev" tag -d fw-test >/dev/null
(cd "$WORK/dev" && "$ROOT/scripts/check-tags.sh") >/dev/null || fail "clean tags reported as shared"
echo "ok clean tags pass"
echo "all tag-release tests passed"
