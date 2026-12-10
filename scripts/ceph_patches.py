#!/usr/bin/env python3
"""Tracking of the Ceph source patches (ADR 0018). Standard library only.

  ceph_patches.py check --root DIR --lists FILE
      Consistency of the patch files, the applied lists and ADR 0015 (a flake check).
  ceph_patches.py notes --root DIR --lists FILE --track NAME [--prev-root DIR --prev-lists FILE --prev-name TAG]
      Markdown "Source patches" section of a release body.

FILE is JSON, {"<track>": ["<path of an applied patch>", ...]} in apply order, from the Nix evaluation of
`ceph-<track>.src.patches` (the flake output `patch-list`, or `nix eval --json` of the attribute for one track).
Only entries under nix/pkgs/ceph/ are ours; nixpkgs' own patches are ignored. DIR is a checkout of the repository.
"""

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

PATCH_DIR = "nix/pkgs/ceph"
ADR = "docs/adr/0015-carry-upstream-backports-on-tentacle.md"
# Every patch file, wherever it is: placement() reports one outside the folders below
PATCH_GLOBS = ["patches/**/*.patch"]
# The folder of a patch says where it applies: common/ on every track, otherwise the track named by the folder
COMMON = "common"
# Plain commit-message patches without a `#` header; ADR 0014 carries what the header would say
HEADERLESS = {"nix/pkgs/ceph/patches/common/0025-blkdev-stacked-devices.patch"}
NUMBERED = re.compile(r"^(\d{4})-[^/]+\.patch$")
SUMMARY_STOP = re.compile(r"^(Upstream:|Own patch|Why:|Test:|Change:|Drop when:|Conflicts:|Umbrella variant|Applies )")


def repo_paths(entries):
    """The repo-relative paths (nix/pkgs/ceph/...) of the entries that are our own patch files, in order."""
    out = []
    for e in entries:
        m = re.search(r"/(" + re.escape(PATCH_DIR) + r"/[^/].*)$", str(e))
        if m:
            out.append(m.group(1))
    return out


def load_lists(path):
    data = json.loads(Path(path).read_text())
    return {track: repo_paths(entries) for track, entries in data.items()}


def header(text):
    """The leading `#` comment lines of a patch, without the marker; [] for a patch that starts with a commit message."""
    lines = []
    for line in text.splitlines():
        if not line.startswith("#"):
            break
        lines.append(line[2:] if line.startswith("# ") else line[1:])
    return lines


def summary(text, limit=200):
    """One line: the header's leading paragraph up to its first sentence (or the commit subject), shortened."""
    h = header(text)
    if h:
        para = []
        for line in h:
            if SUMMARY_STOP.match(line):
                break
            para.append(line.strip())
        s = " ".join(para)
        s = re.sub(r"(?<!e\.g)(?<!i\.e)\.\s.*$", ".", s)  # first sentence
    else:
        s = (text.splitlines() or [""])[0].strip()
    if len(s) > limit:
        s = s[: limit - 3].rsplit(" ", 1)[0] + "..."
    return s


def name_of(path):
    return Path(path).name[: -len(".patch")]


def number(path):
    """The four-digit number of a numbered patch file, else None."""
    n = NUMBERED.match(Path(path).name)
    return n.group(1) if n else None


def adr_rows(adr_text):
    """(tentacle, umbrella) rows of ADR 0015: {number: patch name}, {number: 'yes' | 'no'} (first word of the cell)."""
    tentacle = {}
    for m in re.finditer(r"^\| `((\d{4})-[^`]+)` \|", adr_text, re.M):
        tentacle[m.group(2)] = m.group(1)
    umbrella = {}
    for m in re.finditer(r"^\| (\d{4}(?:, \d{4})*) \| (\w+)", adr_text, re.M):
        for n in m.group(1).split(", "):
            umbrella[n] = m.group(2).lower()
    return tentacle, umbrella


def check_headers(path, text):
    """(errors, warnings) of one numbered patch's header."""
    h = " ".join(header(text))
    errors, warnings = [], []
    if not h:
        return [f"{path}: no `#` header"], []
    if not re.search(r"Upstream:|own patch", h, re.I):
        errors.append(f"{path}: header has neither `Upstream:` nor `Own patch`")
    if not re.search(r"test", h, re.I):
        errors.append(f"{path}: header does not say how it is tested (`Test:`, or why there is no test)")
    if "Drop when:" not in h:
        errors.append(f"{path}: header has no `Drop when:`")
    if "Why:" not in h:
        warnings.append(f"{path}: header has no `Why:` label")
    return errors, warnings


def placement(path, lists):
    """Errors of one patch file whose folder does not match the tracks that apply it."""
    folder = Path(path).parent.name
    by = sorted(t for t, paths in lists.items() if path in paths)
    if not by:
        return []  # reported as not applied
    if folder == COMMON:
        missing = sorted(set(lists) - set(by))
        return [f"{path}: in {COMMON}/ but not applied by {', '.join(missing)}"] if missing else []
    if folder not in lists:
        return [f"{path}: not in {COMMON}/ or a track's folder ({', '.join(sorted(lists))})"]
    others = [t for t in by if t != folder]
    return [f"{path}: in {folder}/ but also applied by {', '.join(others)}"] if others else []


def check(root, lists):
    """(errors, warnings) of the repository at root."""
    root = Path(root)
    errors, warnings = [], []
    base = root / PATCH_DIR

    on_disk = sorted(str(p.relative_to(root).as_posix()) for g in PATCH_GLOBS for p in base.glob(g))
    applied = {p for paths in lists.values() for p in paths}
    for p in on_disk:
        if p not in applied:
            errors.append(f"{p}: patch file is not applied by any track")
        errors += placement(p, lists)
    for track, paths in lists.items():
        if not paths:
            errors.append(f"track {track}: no own patches evaluated (wrong list?)")
        seen = {}
        for p in paths:
            if not (root / p).is_file():
                errors.append(f"{track}: {p} is listed but does not exist")
            num = number(p)
            if num:
                if num in seen:
                    errors.append(f"{track}: patch number {num} applied twice ({seen[num]}, {p})")
                seen[num] = p

    for p in on_disk:
        if p not in HEADERLESS and (root / p).is_file():
            e, w = check_headers(p, (root / p).read_text())
            errors += e
            warnings += w

    adr_path = root / ADR
    if not adr_path.is_file():
        return errors + [f"{ADR} is missing"], warnings
    adr = adr_path.read_text()
    rows_t, rows_u = adr_rows(adr)
    for track, paths in lists.items():
        for p in paths:
            num = number(p)
            if not num:
                errors.append(f"{p}: file name has no four-digit number")
                continue
            if track == "umbrella":
                if num not in rows_u:
                    errors.append(f"umbrella: patch {num} has no row in ADR 0015's Umbrella table")
                elif rows_u[num] != "yes":
                    errors.append(f"umbrella: patch {num} is applied but ADR 0015's Umbrella table says '{rows_u[num]}'")
            else:
                if num not in rows_t:
                    errors.append(f"{track}: patch {num} has no row in ADR 0015's tables")
                elif rows_t[num] != name_of(p):
                    errors.append(f"{track}: ADR 0015 row `{rows_t[num]}` does not match the file {name_of(p)}")
    tentacle_nums = {number(p) for p in lists.get("tentacle", [])} - {None}
    umbrella_nums = {number(p) for p in lists.get("umbrella", [])} - {None}
    for num in sorted(set(rows_t) - tentacle_nums):
        errors.append(f"ADR 0015 has a row for patch {num} but tentacle does not apply it")
    for num, v in sorted(rows_u.items()):
        if v == "yes" and num not in umbrella_nums:
            errors.append(f"ADR 0015's Umbrella table says 'yes' for {num} but umbrella does not apply it")
    return errors, warnings


def digest(root, path):
    f = Path(root) / path
    return hashlib.sha256(f.read_bytes()).hexdigest() if f.is_file() else None


def notes(root, paths, prev=None, prev_name=None):
    """Markdown for one track. paths: applied patch paths in order. prev: (root, paths) of the previous release or None."""
    root = Path(root)
    out = ["### Source patches", ""]
    out.append(f"Applied to the Ceph source, in apply order ({len(paths)}; ADR 0015, 0014):")
    out.append("")
    texts = {}
    for i, p in enumerate(paths, 1):
        text = (root / p).read_text() if (root / p).is_file() else ""
        texts[name_of(p)] = text
        out.append(f"{i}. `{name_of(p)}`: {summary(text) or '(no summary)'}")
    out += ["", f"#### Changes since {prev_name}" if prev_name else "#### Changes since the previous release", ""]
    if prev is None:
        out.append(
            f"The patches of {prev_name} could not be evaluated, so no comparison."
            if prev_name
            else "No previous release to compare with."
        )
        return "\n".join(out) + "\n"
    prev_root, prev_paths = prev
    cur = {name_of(p): digest(root, p) for p in paths}
    old = {name_of(p): digest(prev_root, p) for p in prev_paths}
    added = [n for n in cur if n not in old]
    removed = [n for n in old if n not in cur]
    changed = [n for n in cur if n in old and cur[n] != old[n]]
    lines = [f"- added: `{n}`: {summary(texts[n])}" for n in added]
    lines += [f"- removed: `{n}`" for n in removed]
    lines += [f"- changed: `{n}` (file content differs)" for n in changed]
    out += lines or ["No patch added, removed or changed."]
    return "\n".join(out) + "\n"


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--root", required=True)
    c.add_argument("--lists", required=True)
    n = sub.add_parser("notes")
    n.add_argument("--root", required=True)
    n.add_argument("--lists", required=True)
    n.add_argument("--track", required=True)
    n.add_argument("--prev-root")
    n.add_argument("--prev-lists")
    n.add_argument("--prev-name")
    a = ap.parse_args(argv)

    lists = load_lists(a.lists)
    if a.cmd == "check":
        errors, warnings = check(a.root, lists)
        for w in warnings:
            print(f"warning: {w}")
        for e in errors:
            print(f"error: {e}", file=sys.stderr)
        if errors:
            return 1
        print(f"ok: {sum(len(v) for v in lists.values())} applied entries over {len(lists)} tracks")
        return 0
    prev = None
    if a.prev_root and a.prev_lists:
        prev = (a.prev_root, load_lists(a.prev_lists)[a.track])
    sys.stdout.write(notes(a.root, lists[a.track], prev, a.prev_name))
    return 0


if __name__ == "__main__":
    sys.exit(main())
