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

cephadm writes `Monitoring_Port = 9587` (both tracks) and, on 21.2, `Cqos_Port` into ganesha.conf. Our Ganesha did not
serve 9587: 5.9 was built without `USE_MONITORING` (it needs prometheus-cpp; upstream's image ships it, 1.1.0), so it
did not even know the parameter. 9.16 has the exporter built in, but starts it only with `Enable_Metrics`, which
defaults to false and which the 20.2.5 and 21.2.x templates never set (Ceph main sets it from the new spec option
`enable_nfs_metrics`; 21.2 has none). Now: 5.9 is built with prometheus-cpp; 9.16 defaults `Enable_Metrics` to true
(a one-line source change, an explicit `false` still wins), so the 21.2 scrape target on 9587 is up. Also on 9.16:
`ENABLE_QOS=ON`, which upstream's image has (the `QOS_BLOCK` of exports, `ceph nfs export|cluster qos`).

Not changed: cluster QoS (`Cqos_Port`, port 31311). Ganesha 9.16 does not have it, upstream's v21.2.0 and v21.2.1
images do not either (they log the same "Unknown parameter"); it first appears in V16.0. That would break the pin
above, so Ganesha keeps ignoring the parameter, harmlessly.
