# 8. Companion daemons pinned to upstream's versions

Status: Accepted (2026-10)

## Context

The image ships daemons that are not part of Ceph: NFS-Ganesha, tcmu-runner, ceph-iscsi, libstoragemgmt. nixpkgs has
newer releases of some of them (Ganesha 9.x; upstream's v20.2.4 image ships 5.9). Users migrate an existing cephadm
cluster from upstream's image to ours in place. With Ganesha 9 the NFS export stayed in grace forever after
`ceph orch upgrade`: a different major changes the rados_cluster recovery state it reads and writes.

## Decision

Each companion is packaged at the exact version upstream's `quay.io/ceph/ceph` image ships for that Ceph release
(`rpm -q` in that image), in `nix/pkgs/`. Bumping a Ceph release re-checks these versions.

## Consequences

- Swapping the image changes the build, not the daemon behaviour; `tests/upgrade.sh` covers the migration.
- Ganesha differs per track: 5.9 for Tentacle 20.2.4, 9.16 (`nfs-ganesha-9.16-3`) for Umbrella 21.2.0. tcmu-runner,
  ceph-iscsi (3.9) and libstoragemgmt (1.10.1) are the same in both upstream images.
- We own the old-version packaging (patches against current toolchains) instead of nixpkgs.

## Amendment (2026-11)

Tentacle's Ganesha 5.9 carries one patch (`nix/pkgs/nfs-ganesha.nix`): FSAL_RGW sizes the `--cluster=<name>` buffer
too small, a heap overflow that fortify aborts on every RGW export load when cephadm sets a cluster name (fixed in
9.x). That deviates from "the exact version upstream ships": same version, one memory-safety fix.

Tentacle 20.2.5: upstream's image ships the same companion versions as 20.2.4 (`rpm -q`: `nfs-ganesha-5.9-2`,
`tcmu-runner-1.5.2`, `ceph-iscsi-3.9`, `libstoragemgmt-1.10.1`), so nothing changes here.

## Amendment (2026-12): Ganesha's exporter and QoS as in upstream's image

cephadm writes `Monitoring_Port` (20.2.5, 21.2) and `Cqos_Port` (21.2) into ganesha.conf. We did not serve 9587:
5.9 was built without monitoring (upstream builds it with prometheus-cpp), and 9.16 starts the exporter only with
`Enable_Metrics`, which defaults to false and which no 20.2.5/21.2 template sets. Now 5.9 has prometheus-cpp and 9.16
defaults `Enable_Metrics` to true (an explicit false still wins); 9.16 also gets `ENABLE_QOS`, as upstream's has.

Cluster QoS (`Cqos_Port`) stays out: it is not in 9.16, nor in upstream's 21.2 images (same "Unknown parameter",
harmless), and first ships in Ganesha V16.0, which would break the pin.
