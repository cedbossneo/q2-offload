#!/usr/bin/env bash
# Fail when a v* version tag shares its commit with another tag.
#
# Moonraker's update manager (get_tagged_commits() in update_manager/git_deploy.py) keeps a
# single tag per commit: the oldest one. A stable tag on a beta's commit is then seen as the
# beta and the "stable" channel offers nothing; an fw-* tag on a beta's commit hides the
# beta. scripts/tag-release.sh gives each stable tag its own commit and release.yml puts
# fw-* tags on commits outside main, so no new tag may share a commit with a v* tag.
#
#   check-tags.sh    checks every local tag (run `git fetch --tags` first)
# Used by ci.yml (lint), scripts/tag-release.sh and release.yml before pushing a tag.
set -Eeuo pipefail

# Commits tagged twice before this check existed (published, left as they are)
LEGACY="
0352fc839da0b5780855dbdc494b44a16266e9ca fw-0cee841e3-8c0b4bda v2026.10.29-beta.1
3567853f1f2b96deebd115f9f540cdd8bfe9a425 fw-56a9c605e-8c0b4bda v2026.11.10-beta.1
4a59bedc15fd8e6896f2bc478499462a503558dc v2026.11.01 v2026.11.01-beta.4
4e33a47612195bc74ee9c9f9baab6cb8202dd2fc fw-e6c3e65fd-8c0b4bda v2026.11.28-beta.1
57fddad31d930ec068ad37746558b9a38e22ce8d v2026.11.06 v2026.11.06-beta.3
61cf956585291e53f904146b2e3d2be6b12ad31a fw-020d25e7f-8c0b4bda v2026.10.28-beta.1
62cf43840c2509588eefaf7b6e0b06e09a3ba34b fw-af81d23fe-8c0b4bda v2026.11.07-beta.2
64defa10de9d71462fa9bf439557420b075df60e fw-c63b29510-8c0b4bda v2026.10.19-beta.1
666787e7fcc487e1877a025cf7f58ba0815bdec3 v2026.12.02 v2026.12.02-beta.2
7ad70bea2f3783d4361e0f9c947024e0a87a3fa1 v2026.12.03 v2026.12.03-beta.2
7c7b07559450d71354804b80760454ebf5f579bd v2026.11.06-beta.6 v2026.11.06.2
7fa494acd999759c474c3e443a917a28233cd4f8 v2026.11.05-beta.8 v2026.11.05.1
7fb34864c51d1c77f48bf27b3c81d6318fdb4f3e fw-c9559fa04-8c0b4bda v2026.11.21-beta.1
8c047b6fd7d0fc29695d60d58633e5c43afc3284 fw-ee2c6fb6b-8c0b4bda v2026.10.22-beta.1
94ffdff833675df7c08cae6550ef220416403121 fw-a86759335-8c0b4bda v2026.11.19-beta.1
992c2422e43dae09a63e437cdb7aaa0d8b4746bc fw-282db764d-8c0b4bda v2026.11.09-beta.1
b5c8107ce8281205e2f6e621132e0a723709b3dd fw-a08fc79fc-8c0b4bda v2026.10.21-beta.1
c41b406a3ebd4651b2ce6171294772cf053c2de7 v2026.11.25 v2026.11.25-beta.2
d24ddd91e3e8a6da746e464c6c23d64e05f0881d v2026.11.05 v2026.11.05-beta.6
d3356cd0b4322d8ec8de56468507b847a1efda11 fw-b670adc92-8c0b4bda v2026.11.20-beta.1
db714762a668d95cb93cdba89de84bbe04016985 fw-29d4ec2d6-8c0b4bda v2026.11.11-beta.1
dc617aa1419e4f534f7ab049bebcd460693678c9 v2026.11.06-beta.5 v2026.11.06.1
e7b367aa9177b25ee35960ec7ab661b27297be82 fw-7558e8c2f-8c0b4bda v2026.11.25-beta.3
feceb06f56cd14835fd8d7fcc06f0ef0d60e6834 v2026.11.11 v2026.11.11-beta.2
"

bad=0
while read -r sha; do
    tags="$(git tag --points-at "$sha" | tr '\n' ' ' | sed 's/ $//')"
    grep -Eq '(^| )v[0-9]' <<<"$tags" || continue
    grep -qxF "${sha} ${tags}" <<<"$LEGACY" && continue
    echo "ERROR: ${sha:0:9} carries a v* tag and another tag: ${tags}" >&2
    bad=1
done < <(git for-each-ref --format='%(*objectname) %(objectname)' refs/tags \
    | awk '{print $1}' | sort | uniq -d)  # the commit (lightweight: its only field)
[ "$bad" = 0 ] || { echo "Moonraker sees only one tag per commit: give each tag its own commit." >&2; exit 1; }
echo "tags ok: no v* tag shares a commit"
