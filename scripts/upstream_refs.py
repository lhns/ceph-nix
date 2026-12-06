#!/usr/bin/env python3
"""Re-check the upstream references of the Ceph patch headers (ADR 0018). Read-only, standard library plus `gh`.

For every ceph/ceph PR named in a header under nix/pkgs/ceph/ it prints the PR's state and flags what needs a decision:

  MERGED   the PR is merged (the patch may be droppable, or a backport may still be missing)
  RELEASED a release newer than the carried version contains the merge: drop the patch
  CLOSED   closed without a merge
  CHANGED  an open PR no longer contains the commit our header names (force-pushed or rewritten): regenerate the patch
  UPDATED  an open PR was updated after the patch file was added (informational, comments count too)

"in tags": the release tags of the track (the carried version and newer 20.2.x / 21.2.x) that contain the PR's merge
commit. A PR against main shows the tags only if the commit itself is in them, not its backports.
Tracker issues are listed, not queried. Network or API errors are reported as notes and never fail the run.

  upstream_refs.py [--root DIR] [--tentacle 20.2.5] [--umbrella 21.2.0]     (markdown on stdout)

Needs `gh` with a token (GH_TOKEN or `gh auth login`); public data only.
"""

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

REPO = "ceph/ceph"
PATCH_DIR = "nix/pkgs/ceph"
TRACK_LINES = {"tentacle": "20.2", "umbrella": "21.2"}

PR_PATTERNS = [
    re.compile(r"ceph/ceph#(\d+)"),
    re.compile(r"(?:\bPR|\bpull|[Bb]ackport|\bupstream|\bUpstream:)\s*#(\d+)"),
    re.compile(r"github\.com/ceph/ceph/pull/(\d+)"),
]
SHA = re.compile(r"\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{8,40}\b")


def header_text(text):
    out = []
    for line in text.splitlines():
        if not line.startswith("#"):
            break
        out.append(line[2:] if line.startswith("# ") else line[1:])
    return " ".join(out)


def references(text):
    """(PR numbers, tracker numbers, commit shas) named in a patch header."""
    h = header_text(text)
    prs = set()
    for pat in PR_PATTERNS:
        prs.update(pat.findall(h))
    # "tracker 74015", "trackers 81592, 81798", "https://tracker.ceph.com/issues/81592 and /81798": the numbers of
    # the clause after the word, except those named as a PR
    trackers = set()
    for m in re.finditer(r"[Tt]rackers?[^.;()]*", h):
        trackers.update(re.findall(r"\d{4,6}", m.group(0)))
    for m in re.finditer(r"tracker\.ceph\.com/issues/(\d+)((?:\s*(?:,|and)\s*/\d+)*)", h):
        trackers.update([m.group(1), *re.findall(r"\d+", m.group(2))])
    trackers -= prs
    return sorted(prs, key=int), sorted(trackers, key=int), sorted(set(SHA.findall(h)))


def carried(text):
    """The PRs named in the `Upstream:` field of a header (what the patch is made from), not those named in passing."""
    h = header_text(text)
    m = re.search(r"Upstream:(.*?)(?:\b(?:Why|Test|Change|Drop when|Conflicts|Applies|Touches|Includes):|$)", h)
    return set(references("# " + m.group(1))[0]) if m else set()


def gh_json(args):
    r = subprocess.run(["gh", "api", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout).strip().splitlines()[-1] if (r.stderr or r.stdout).strip() else "gh failed")
    return r.stdout.strip() if "--jq" in args else json.loads(r.stdout)


def version_key(v):
    return tuple(int(x) for x in re.findall(r"\d+", v))


def release_tags(api, line, since):
    """Tags v<line>.N with N at or after `since` (a version string), oldest first; [] and a note on failure."""
    refs = api([f"repos/{REPO}/git/matching-refs/tags/v{line}."])
    tags = [r["ref"].removeprefix("refs/tags/") for r in refs]
    tags = [t for t in tags if re.fullmatch(r"v\d+\.\d+\.\d+", t) and version_key(t) >= version_key(since)]
    return sorted(tags, key=version_key)


def in_tag(api, sha, tag):
    """Is the commit an ancestor of (or the same as) the tag?"""
    status = api([f"repos/{REPO}/compare/{tag}...{sha}", "--jq", ".status"])
    return status in ("behind", "identical")


def pr_info(api, num, shas, is_carried=True):
    pr = api([f"repos/{REPO}/pulls/{num}"])
    info = {
        "num": num,
        "title": pr["title"],
        "state": "merged" if pr.get("merged_at") else pr["state"],
        "base": pr["base"]["ref"],
        "updated": pr["updated_at"][:10],
        "merged_at": (pr.get("merged_at") or "")[:10],
        "merge_sha": pr.get("merge_commit_sha"),
        "head": pr["head"]["sha"][:10],
        "changed": False,
    }
    if info["state"] == "open" and shas and is_carried:
        commits = [c["sha"] for c in api([f"repos/{REPO}/pulls/{num}/commits?per_page=100"])]
        ours = [s for s in shas if any(c.startswith(s) for c in commits)]
        # our header names the commit(s) of this PR among others (its main commit, a backport); none of them
        # present means the PR was rewritten (or the shas belong to other PRs, which `shas` cannot tell apart)
        info["changed"] = not ours
        info["matched"] = len(ours)
    return info


def added_date(root, path):
    try:
        r = subprocess.run(
            ["git", "-C", str(root), "log", "--diff-filter=A", "--format=%aI", "--", str(path)],
            capture_output=True, text=True,
        )
    except OSError:  # no git: no date, no UPDATED flag
        return ""
    lines = r.stdout.split()
    return lines[-1][:10] if r.returncode == 0 and lines else ""


def collect(root, patch_files=None):
    """{PR: [patch names]}, {PR: shas of those headers}, {tracker: [patch names]}, {patch: date added}, {carried PRs}."""
    root = Path(root)
    base = root / PATCH_DIR
    files = patch_files or sorted(p for g in ("patches/*.patch", "patches/umbrella/*.patch", "*.patch") for p in base.glob(g))
    prs, shas, trackers, dates, carry = {}, {}, {}, {}, set()
    for f in files:
        text = f.read_text()
        p, t, s = references(text)
        carry.update(carried(text))
        name = f.relative_to(base).as_posix().removesuffix(".patch")
        dates[name] = added_date(root, f)
        for n in p:
            prs.setdefault(n, []).append(name)
            shas.setdefault(n, set()).update(s)
        for n in t:
            trackers.setdefault(n, []).append(name)
    return prs, shas, trackers, dates, carry


def report(root, versions, api=gh_json):
    prs, shas, trackers, dates, carry = collect(root)
    notes = []
    tags = {}
    for track, line in TRACK_LINES.items():
        try:
            tags[track] = release_tags(api, line, versions[track])
        except Exception as e:  # network or API error: a note, not a failure
            tags[track] = []
            notes.append(f"release tags of {track} ({line}.x) not read: {e}")
    out = ["## Upstream references of the Ceph patches", ""]
    rows, flags = [], []
    for num in sorted(prs, key=int):
        patches = ", ".join(f"`{n}`" for n in sorted(set(prs[num])))
        try:
            info = pr_info(api, num, sorted(shas[num]), num in carry)
        except Exception as e:
            notes.append(f"#{num} ({patches}) not read: {e}")
            rows.append(f"| [#{num}](https://github.com/{REPO}/pull/{num}) | {patches} | unknown | | | |")
            continue
        flag = []
        if info["state"] == "merged":
            flag.append("MERGED")
        elif info["state"] == "closed":
            flag.append("CLOSED")
        if info["changed"]:
            flag.append("CHANGED")
        added = [dates.get(n, "") for n in set(prs[num])]
        added = min((d for d in added if d), default="")
        if info["state"] == "open" and added and info["updated"] > added:
            flag.append("UPDATED")
        contained = ""
        released = []
        if info["state"] == "merged" and info["merge_sha"]:
            parts = []
            for track, ts in tags.items():
                got = []
                for t in ts:
                    try:
                        if in_tag(api, info["merge_sha"], t):
                            got.append(t)
                    except Exception as e:
                        notes.append(f"#{num} against {t}: {e}")
                if got:
                    released += [t for t in got if version_key(t) > version_key(versions[track])]
                    parts.append(f"{track}: " + ", ".join(got))
            contained = "; ".join(parts) or "none of the carried releases"
        if released:
            flag.append("RELEASED(" + ",".join(released) + ")")  # newer than the carried version: drop
        state = info["state"] + (f" into `{info['base']}` on {info['merged_at']}" if info["state"] == "merged" else "")
        rows.append(
            f"| [#{num}](https://github.com/{REPO}/pull/{num}) {info['title'][:60]} | {patches} | {state} | "
            f"{info['updated']} | {contained} | {' '.join(flag)} |"
        )
        if flag:
            flags.append(f"- #{num} ({patches}): {' '.join(flag)}")
    out += ["Carried Ceph versions: " + ", ".join(f"{t} {v}" for t, v in versions.items()), ""]
    out += ["### Needs a look", ""] + (flags or ["Nothing flagged."]) + [""]
    out += ["| PR | Patch | State | Updated | In tags | Flags |", "| --- | --- | --- | --- | --- | --- |"] + rows + [""]
    if trackers:
        out += ["### Trackers named (not queried)", ""]
        out += [f"- [{n}](https://tracker.ceph.com/issues/{n}): " + ", ".join(f"`{p}`" for p in sorted(set(v))) for n, v in sorted(trackers.items(), key=lambda kv: int(kv[0]))]
        out.append("")
    if notes:
        out += ["### Notes", ""] + [f"- {n}" for n in notes] + [""]
    return "\n".join(out)


def default_versions(root):
    text = (Path(root) / PATCH_DIR / "default.nix").read_text()
    # advisory only: the versions to look for newer tags from (the patch list itself never comes from here)
    found = re.findall(r'cephSource "(\d+\.\d+\.\d+)"', text)
    return {"tentacle": found[0], "umbrella": found[1]} if len(found) >= 2 else {"tentacle": "20.2.0", "umbrella": "21.2.0"}


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--root", default=str(Path(__file__).resolve().parent.parent))
    ap.add_argument("--tentacle")
    ap.add_argument("--umbrella")
    a = ap.parse_args(argv)
    versions = default_versions(a.root)
    if a.tentacle:
        versions["tentacle"] = a.tentacle
    if a.umbrella:
        versions["umbrella"] = a.umbrella
    print(report(a.root, versions))
    return 0


if __name__ == "__main__":
    sys.exit(main())
