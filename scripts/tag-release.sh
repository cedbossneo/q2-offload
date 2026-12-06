#!/usr/bin/env bash
# Version tags followed by Moonraker's update channels (channel: in host/moonraker.conf):
#   tag-release.sh beta [<commit>]   vYYYY.MM.DD-beta.N on a commit of main that passed CI
#   tag-release.sh stable [<tag>]    vYYYY.MM.DD[.N] for a beta tag tested on a printer
#                                    (default: the latest beta)
#
# Moonraker keeps one tag per commit, the oldest (get_tagged_commits() in
# update_manager/git_deploy.py): a stable tag on its beta's commit would be read as the beta,
# and the stable channel would offer nothing. So a stable tag goes on its own commit: an
# empty "release: vYYYY.MM.DD" commit on top of the beta (same files as the tested beta),
# merged into main. scripts/check-tags.sh refuses any tag that would share a commit with a
# v* tag. Tags are annotated: git describe, which Moonraker uses for the installed version,
# prefers them. Used by ci.yml, bump.yml and promote.yml.
set -Eeuo pipefail

BOT_NAME=q2-offload-bot
BOT_EMAIL=q2-offload-bot@users.noreply.github.com
PUSH_ATTEMPTS=3
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export GIT_AUTHOR_NAME="$BOT_NAME" GIT_AUTHOR_EMAIL="$BOT_EMAIL"
export GIT_COMMITTER_NAME="$BOT_NAME" GIT_COMMITTER_EMAIL="$BOT_EMAIL"

die() { echo "ERROR: $*" >&2; exit 1; }
tag_exists() { git rev-parse -q --verify "refs/tags/$1" >/dev/null; }
fetch() { git fetch -q --tags origin main; }

# Annotated tag, refused when it would share its commit with another tag
make_tag() {
    local tag="$1" commit="$2"
    git tag -a "$tag" -m "q2-offload ${tag}" "$commit"
    "${HERE}/check-tags.sh" >/dev/null || { git tag -d "$tag" >/dev/null; die "not tagging ${tag}"; }
}

tag_beta() {
    local commit existing base n
    commit="$(git rev-parse "${1:-HEAD}^{commit}")"
    # Any v* tag: a beta, or the release commit of a stable version
    existing="$(git tag --points-at "$commit" -l 'v*' | head -1)"
    [ -z "$existing" ] || { echo "${commit} is already ${existing}"; return 0; }
    base="v$(date -u +%Y.%m.%d)"
    n=1
    while tag_exists "${base}-beta.${n}"; do n=$((n + 1)); done
    make_tag "${base}-beta.${n}" "$commit"
    git push -q origin "refs/tags/${base}-beta.${n}"
    echo "${base}-beta.${n} -> ${commit}"
}

latest_beta() {
    git tag -l 'v*-beta.*' --merged origin/main --sort=-creatordate | head -1
}

# The stable tag already made for this beta commit: on its release commit (child of the
# beta), or on the beta commit itself (versions promoted before release commits)
stable_of() {
    local commit="$1" t c
    for t in $(git tag -l 'v*' --merged origin/main | grep -v -- '-beta\.'); do
        c="$(git rev-parse "${t}^{commit}")"
        if [ "$c" = "$commit" ] || [ "$(git rev-parse -q --verify "${c}^1" || true)" = "$commit" ]; then
            echo "$t"; return 0
        fi
    done
}

# Push the release commit and its tag, with main moved to include it, in one atomic push
promote_once() {
    local src="$1" commit="$2" tag="$3" release tip main_new
    release="$(git commit-tree "${commit}^{tree}" -p "$commit" -m "release: ${tag}" \
        -m "Promoted from ${src}, with the same files.")"
    tip="$(git rev-parse origin/main)"
    if [ "$tip" = "$commit" ]; then
        main_new="$release"
    else
        # main already went further: keep its files, record the release commit as merged
        main_new="$(git commit-tree "${tip}^{tree}" -p "$tip" -p "$release" -m "Merge release ${tag}")"
    fi
    make_tag "$tag" "$release"
    if git push -q --atomic origin "${main_new}:refs/heads/main" "refs/tags/${tag}"; then
        echo "${tag} -> ${release} (release commit of ${src}), main -> ${main_new}"
        return 0
    fi
    git tag -d "$tag" >/dev/null
    return 1
}

tag_stable() {
    local src="${1:-}" commit existing tag n attempt
    [ -n "$src" ] || src="$(latest_beta)"
    [ -n "$src" ] || die "no beta tag on main yet"
    [[ "$src" =~ ^v[0-9]{4}\.[0-9]{2}\.[0-9]{2}-beta\.[0-9]+$ ]] || die "'${src}' is not a beta tag (vYYYY.MM.DD-beta.N)"
    tag_exists "$src" || die "no tag ${src}"
    commit="$(git rev-parse "${src}^{commit}")"
    for attempt in $(seq "$PUSH_ATTEMPTS"); do
        git merge-base --is-ancestor "$commit" origin/main || die "${src} is not on main"
        existing="$(stable_of "$commit")"
        [ -z "$existing" ] || { echo "${src} is already stable as ${existing}"; return 0; }
        tag="${src%-beta.*}"
        n=1
        while tag_exists "$tag"; do tag="${src%-beta.*}.${n}"; n=$((n + 1)); done
        promote_once "$src" "$commit" "$tag" && return 0
        echo "main moved during the promotion (attempt ${attempt}), retrying" >&2
        fetch
    done
    die "could not push ${tag}: main keeps moving"
}

kind="${1:-}"
fetch
case "$kind" in
    beta) tag_beta "${2:-}" ;;
    stable) tag_stable "${2:-}" ;;
    *) die "usage: tag-release.sh beta [<commit>] | stable [<beta tag>]" ;;
esac
