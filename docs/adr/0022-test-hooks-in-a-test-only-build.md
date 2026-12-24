# 22. Test hooks live in a test-only Ceph build

Status: Accepted (2026-12). Supersedes the sentence in [0015](0015-carry-upstream-backports-on-tentacle.md) that patch 0036
carries the test hook `osd_debug_shard_map_advance_delay`.

## Context

Patch 0036 (the PG-split race fix) also added a dev option, `osd_debug_shard_map_advance_delay`, and a sleep in
`OSD::consume_map()`. Only `test-pg-split-race` uses it, to widen the race window. Because it was in 0036, every
production build and release carried a test option that nothing outside the test sets.

## Decision

- A test hook is a patch of its own, stored beside the test (`nix/tests/pg-split-race/shard-map-advance-delay.patch`),
  outside `nix/pkgs/ceph/patches/`. Production patch lists, the release notes and `scripts/ceph_patches.py` never see it.
  The fix patch carries the fix only.
- `nix/pkgs/ceph` builds each track twice from the same patch lists: `ceph-<track>` (production) and
  `ceph-<track>-split-hook`, which appends the hook patch to `ceph-src`'s patches. Only the test's `osd-cluster.nix`
  takes the variant; no image, release or other test does.
- The `-split-hook` build is cached by the vm-tests workflow (`ceph-build` action input `package`, `save: true` for
  the pg-split-race jobs). ADR 0013's rule that only the ceph workflow saves is about the released bytes; this variant is
  never released, so saving it from vm-tests does not replace anything that was shipped.

## Consequences

- Production Ceph has no test-only option; its behaviour is otherwise unchanged. The evidence for 0036 (without the
  fix it asserts in 7-8 of 12 cycles) still holds: the hook's code is unchanged.
- A second Ceph build per track (2-3 h) exists for the one test; the first vm-tests run after a change to any Ceph patch
  builds it before the test, which fits the 360 minute job timeout, and later runs restore it.
- A new hook is another patch file next to its test and another package variant; it must apply with no fuzz on top of the
  track's whole patch stack (ADR 0015).
