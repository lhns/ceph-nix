# 18. Track the Ceph source patches: release body, consistency check, upstream re-check

Status: Accepted (2026-12)

## Context

Both tracks carry patches on the Ceph source (ADR 0014, 0015, 0017): 19 files, some per track, with variants for
Umbrella. What a given release contains was readable only from `default.nix` at its commit; the per-patch tables of ADR
0015, the lists in `default.nix` and the files in `patches/` were kept in step by hand; and nothing noticed when an
upstream PR we carry was merged, rewritten or released, except someone reading the PR page.

## Decision

Three small pieces. The release body and the check read the patch lists from the Nix evaluation
(`ceph-<track>.src.patches`, so exactly what was built), not from `default.nix`; the upstream re-check reads the headers
of all patch files and takes only the carried versions from `default.nix` (to look for newer tags). The code is `scripts/ceph_patches.py` and `scripts/upstream_refs.py`, standard
library only, with unit tests in `scripts/tests/`.

- Release body: `release.yml` adds "Source patches" to each release: the applied patches in apply order (file name and
  the one-line summary of the header), and "Changes since <previous release of this Ceph version>": patches added,
  removed or changed, compared by file content with the tree of the previous release's tag. The tooling is taken from
  main's head, the evaluation from the image's commit and the previous tag; if the previous one cannot be evaluated the
  body says so instead of listing changes.
- Consistency check: the flake check `patch-tracking` (run by `nix flake check` in `nix.yml`) fails when a patch file
  is not applied by any track or a listed one does not exist; when a patch applied on a track has no row in ADR 0015
  (the Tentacle tables, the Umbrella table with its yes/no, or a mention for the unnumbered blkdev patch, which ADR 0014
  also has to name); when a table row has no applied patch or its name differs from the file; and when a numbered
  header lacks the upstream (`Upstream:` or `Own patch`), a test statement or `Drop when:`. A missing `Why:` is only a
  warning: four older headers (0003, 0012, 0013, 0014) have none, and editing a patch file changes `ceph-src`, so a
  two-track Ceph rebuild and a new release for a comment. They get it with their next real change.
- Upstream re-check: `scripts/upstream_refs.py` (workflow `upstream-refs`, manual and monthly) lists every ceph/ceph PR
  named in a header with its state, base branch, last update and the release tags that contain the merge, and flags
  MERGED, RELEASED (a release newer than the carried version has it: drop the patch), CLOSED, CHANGED (an open PR no
  longer contains the commit our header names: regenerate) and UPDATED (open PR touched after the patch was added).
  Trackers are listed, not queried. It uses `gh api` with the workflow's `GITHUB_TOKEN` and reports API errors as
  notes. ADR 0015 requires a run with every `cephSource` bump.

## Consequences

- A release says what is in it; a patch added, dropped or edited is visible in the body of the release that has the
  change, with no reading of the diff.
- Adding a patch means adding its row to ADR 0015 (and an Umbrella row) in the same change, or CI fails. The check does
  not run on docs-only pushes (`nix.yml` ignores `docs/**`); the next push that touches anything else finds the drift.
- The re-check is advisory and heuristic: PR numbers are read from the header text (`ceph/ceph#N`, `PR #N`, `backport
  #N`), commit ids from hex words. A new header style may need the script adjusted. A PR against main shows a release
  tag only when the merge commit itself is in it, not through its backport.
- The scripts and the new workflow are in `paths-ignore` of `ceph.yml` and `vm-tests.yml` (and the release gate's
  pathspecs), so changing them builds nothing.

## Amendment (2026-12): no unnumbered patches
The blkdev patch is now `0025-blkdev-stacked-devices.patch` (ADR 0014 amendment). The check no longer has a case for
unnumbered patches, so it needs a row in ADR 0015's tables like the others, and a file name without a four-digit number
is an error. It stays exempt from the `#` header check (`HEADERLESS` in `scripts/ceph_patches.py`).

## Amendment (2026-12): the folder says where a patch applies
The patch files moved into `patches/common/` (applied unchanged by both tracks), `patches/tentacle/` and
`patches/umbrella/` (that track only), ADR 0015. The check reads every `.patch` under `patches/` and fails when a file
in `common/` is not applied by every track, a file in a track's folder is applied by another track, or a file is outside
these folders. File names did not change, so the move changed no store path and rebuilt nothing. The upstream re-check
takes a patch's add date across the move (`git log --follow`).
