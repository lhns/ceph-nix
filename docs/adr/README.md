# Architecture decision records

- [0001](0001-build-ceph-from-source-with-nix.md) Build Ceph from source with Nix
- [0002](0002-parity-with-the-upstream-image.md) Parity with the upstream Ceph image
- [0003](0003-releases.md) Release each built image once, only when it changed (identity superseded by 0013)
- [0004](0004-ceph-on-nixos-via-cephadm.md) Run Ceph on NixOS via cephadm with our image
- [0005](0005-opencas-from-the-fork.md) OpenCAS from the fork as a flake input (superseded by 0009)
- [0006](0006-test-strategy.md) Test strategy
- [0007](0007-self-hosted-builder-and-cache.md) Self-hosted builder and binary cache (superseded by 0010)
- [0008](0008-companions-pinned-to-upstream-versions.md) Companion daemons pinned to upstream's versions
- [0009](0009-opencas-in-its-own-repo.md) OpenCAS in its own repository (re-export superseded by 0012)
- [0010](0010-hosted-runners-and-actions-cache.md) GitHub-hosted runners and the Actions cache for Umbrella (superseded by 0011)
- [0011](0011-both-tracks-built-with-shared-overrides.md) Both Ceph tracks are our builds, with shared overrides
- [0012](0012-opencas-only-for-tests.md) OpenCAS only as a test input
- [0013](0013-release-identity-from-store-paths.md) Release identity from store paths, not layer bytes
- [0014](0014-carry-the-blkdev-stacked-devices-patch.md) Carry a patch for device ids of OSDs on stacked devices
- [0015](0015-carry-upstream-backports-on-tentacle.md) Carry upstream fixes and own patches the Ceph releases lack
- [0017](0017-disk-locate-led.md) Disk locate LED: identity by by-id link, time-bound idle blinker, two mgr patches
- [0018](0018-patch-tracking.md) Track the Ceph source patches: release body, consistency check, upstream re-check
- [0019](0019-ceph-build-as-release-asset.md) The Ceph build as release assets (amends 0010 and 0011)
