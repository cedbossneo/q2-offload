"""The version Moonraker's update manager offers on a channel, for a git checkout.
Same steps as get_tagged_commits() and _get_upstream_version() in
moonraker/components/update_manager/git_deploy.py (Moonraker 73e8d797): one tag per commit,
the last one listed by `for-each-ref --sort=-creatordate` (the oldest) wins, then the first
commit whose tag fits the channel. Prints the tag, or "?" when nothing is offered.
Usage: python3 moonraker_upstream.py <repo> <stable|beta> [<remote/branch>]"""
import re
import subprocess
import sys

FMT = ("%(if)%(*objecttype)%(then)%(*objecttype) %(*objectname)"
       "%(else)%(objecttype) %(objectname)%(end) %(refname)")
# PEP 440 versions as Moonraker parses tags: a final release has no pre-release part
VERSION = re.compile(r"^v?\d+(\.\d+)*(?P<pre>-?(a|alpha|b|beta|rc)\.?\d*)?$", re.I)


def tagged_commits(repo, tip):
    out = subprocess.run(
        ["git", "-C", repo, "for-each-ref", "--count=100", "--sort=-creatordate",
         "--contains=HEAD", f"--merged={tip}", f"--format={FMT}", "refs/tags"],
        capture_output=True, text=True, check=True).stdout
    commits = {}
    for line in out.split("\n"):
        parts = line.strip().split()
        if len(parts) != 3 or parts[0] != "commit":
            continue
        commits[parts[1]] = parts[2].split("/")[-1]
    return commits


def upstream(repo, channel, tip="origin/main"):
    for tag in tagged_commits(repo, tip).values():
        m = VERSION.match(tag)
        if not m:
            continue
        pre = (m.group("pre") or "").lower()
        if channel == "stable" and not pre:
            return tag
        if channel == "beta" and not pre.lstrip("-.").startswith("a"):
            return tag
    return "?"


if __name__ == "__main__":
    print(upstream(*sys.argv[1:]))
