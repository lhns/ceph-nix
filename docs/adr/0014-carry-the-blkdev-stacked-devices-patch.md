# 14. Carry a patch for device ids of OSDs on stacked devices

Status: Accepted (2026-12)

## Context

`get_raw_devices()` (`src/common/blkdev.cc`) maps an OSD's block device to the physical disks under it, but only
follows `/sys/block/<dev>/slaves` for `dm-*`. An OSD on Open-CAS (`cas1-1`), md or bcache reports no `device_ids`, so
its disks are missing from `ceph device ls` and the devicehealth SMART scrape. Unchanged in Ceph 20.2.5, 21.2.0 and
main; no upstream issue or PR exists. The owner decided not to file one, so there is no path to drop the patch.

## Decision

Both tracks apply `nix/pkgs/ceph/blkdev-stacked-devices.patch` to the source (`ceph-src`, `common.nix`): recurse through
`slaves` for any device that has them, deduplicate, and map partitions to the whole disk (and continue from it, so
`md0p1` or `cas1-1p1` reach the disks under the stacked device). A dm device without slaves still reports nothing, as
before. The patch applies unchanged to 20.2.5 and 21.2.0, before the patches of ADR 0015 (none touches `blkdev.cc`).
It keeps a descriptive name, not a number, so it cannot collide with the numbered patches; ADR 0015 lists it with the
other patches (and ADR 0018 tracks it like them).

Only Open-CAS is tested: the ceph-host VM test puts an OSD on `LV -> cas1-1 -> LV -> emulated NVMe disk` and asserts
the OSD's `devices`/`device_ids`, its entry in `ceph device ls`, and real SMART data after
`ceph device scrape-health-metrics`; a plain LVM OSD must report its disk as before. md and bcache follow from the
same `slaves` logic but are untested.

## Consequences

- Like the ADR 0015 patches, this is a difference from upstream in Ceph code, not only in build flags (ADR 0002); on
  Umbrella it was the first besides nixpkgs' two (s3select, mgr interpreter). A release bump must still apply the
  patch; a failure is loud (the source derivation fails). Drop the patch if upstream fixes the function.
- A cached Ceph build is invalidated once (about 2 h per track).
- Open-CAS: only the backing (core) disk is associated with the OSD; the cache device is not a slave of `cas1-1`.
  bcache links the cache device as a slave too, so an OSD on bcache would report the cache SSD as well as the backing
  disk; md reports all its members. Neither is tested.
- devicehealth: more disks are now known per OSD, so more are scraped. Production has
  `device_failure_prediction_mode none`, so nothing is marked out from the metrics. If prediction is ever enabled
  with `diskprediction_local`, set `mgr/devicehealth/self_heal false` first: otherwise a predicted failure of a
  shared disk (an Open-CAS core, a cache SSD, an md member) can mark out every OSD on it.

## Amendment (2026-12): numbered
The patch moved to `nix/pkgs/ceph/patches/0025-blkdev-stacked-devices.patch`, numbered like the others (owner's wish).
Content, application point and order are unchanged: `common.nix` still applies it to both tracks, first, before the
per-track lists of `default.nix`; the number only names the file, the lists define the order. ADR 0015 lists it as 0025
and `scripts/ceph_patches.py` (ADR 0018) treats it as a numbered patch, exempt from the `#` header check. The rename
changed the source derivation's store path name, so Ceph was rebuilt once on both tracks.
Since then in `patches/common/` (ADR 0018 amendment of the folder layout), same name, no rebuild.
