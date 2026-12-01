# 14. Carry a patch for device ids of OSDs on stacked devices

Status: Accepted (2026-12)

## Context

`get_raw_devices()` (`src/common/blkdev.cc`) maps an OSD's block device to the physical disks under it, but only
follows `/sys/block/<dev>/slaves` for `dm-*`. An OSD on Open-CAS (`cas1-1`), md or bcache reports no `device_ids`, so
its disks are missing from `ceph device ls` and the devicehealth SMART scrape. Unchanged in Ceph 20.2.5, 21.2.0 and
main; no upstream issue or PR exists. The owner decided not to file one, so there is no path to drop the patch.

## Decision

Both tracks apply `nix/pkgs/ceph/blkdev-stacked-devices.patch` to the source (`ceph-src`, `common.nix`): recurse through
`slaves` for any device that has them, deduplicate, and keep partitions mapping to the whole disk. The patch applies
unchanged to 20.2.5 and 21.2.0. The ceph-host VM test (OSD on an LV on an Open-CAS device) asserts the OSD's
`devices`/`device_ids`, its entry in `ceph device ls`, and that `ceph tell osd.N smart` reports the backing disk.

## Consequences

- Besides nixpkgs' two patches (s3select, mgr interpreter), the image now differs from upstream in Ceph code, not only
  in build flags (ADR 0002). A release bump must still apply the patch; a failure is loud (the source derivation
  fails). Drop the patch if upstream fixes the function.
- A cached Ceph build is invalidated once (about 2 h per track).
- Only the backing (core) disk is associated with the OSD; Open-CAS and bcache cache devices are not slaves.
