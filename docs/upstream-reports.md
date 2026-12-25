# Upstream bug reports (drafts, not filed)

Ten problems found while testing this image. They are not packaging bugs: upstream's own images behave the same,
which the control legs in CI show. Each draft says what the repo's code, comments and tests establish; where that is
thin, the draft says so instead of guessing. Check each against current upstream before filing.

## 1. ceph-csi: e2e `setClusterName` does not wait for the rollout it causes

- Component: ceph-csi, `e2e/operator.go` (`OperatorDeployment.setClusterName`), operator-deployment mode.
- Symptom: the first RBD PVC after the cluster name is set sometimes fails the e2e check that the journal omap object
  count is back to its previous value. The patch of the `OperatorConfig` makes the operator roll out the CSI plugin
  deployment and daemonset; a `CreateVolume` that reaches a controller plugin pod being replaced leaves its journal
  object behind (leaked).
- Reproduction: run the acceptance e2e (`--operator-deployment`, RBD) against a Rook cluster; intermittent, seen in
  our CI (`tests/e2e.sh`). `setEnableFencing` in the same file already waits for the rollout; `setClusterName` returns
  right after the `kubectl patch`.
- Suggested fix: do what `setEnableFencing` does: read the deployment generation before patching and wait for the
  generation change and the rollout afterwards. `tests/ceph-csi-e2e-setclustername.patch` does that by moving the wait
  into a shared `waitForRollout(oldGeneration)` helper; it applies to the release tags we test.
- Thin facts: we have not shown why a `CreateVolume` interrupted by a pod replacement leaves the journal object (the
  driver's undo path may be worth a look; if it is a driver bug, the e2e wait only hides it). We only know the
  omap-count failure disappears with the wait.

## 2. Ceph mgr: `ceph orch device light on|off` ignores a failed blink

- Component: mgr, `orchestrator` module (`OrchestratorCli.light_on`, `light_off`, `_refresh_health`) and cephadm's
  `blink_device_light`. Read in v20.2.5, v21.2.0 and main (identical code).
- Symptom: `light_on` adds the device to the set, then returns `str(completion.result)` without `raise_if_exception`:
  when the blink command fails it prints `None`, exits 0, and the device stays in `ceph device ls-lights` and in
  `DEVICE_IDENT_ON`. In `light_off` the try/except around the blink can never fire, so a failed `off` clears the set
  while the light keeps running, and `--force` (whose comment describes the intended behaviour) does nothing special.
  `_refresh_health` lists `self.ident` under `DEVICE_FAULT_ON`. cephadm's `blink_device_light` runs the command with
  `error_ok=True` and raises `OrchestratorError` without the command's stderr. The `is None` check on the locations
  in `light_on` is dead (`_get_device_locations` returns a list).
- Reproduction (`tests/cephadm.sh`, E1): set `mgr/cephadm/blink_device_light_cmd` to `sh -c 'echo boom >&2; exit 3'`
  and run `ceph device light on <devid>`: `None`, exit 0, device in `ls-lights`. The dashboard's identify button
  (`controllers/host.py`, on, sleep, off in one task) is affected the same way.
- Suggested fix: ceph-nix patch 0014: `raise_if_exception` on the blink in both commands, undo the set on a failed
  `on`, keep it on a failed `off` unless `--force`, the stderr in the error, `self.fault` in the health detail.
- Note found on the way: `TemplateMgr.render` reads the global `mgr/cephadm/blink_device_light_cmd` first and the
  per-host key only when the global one is unset, which the `blink_device_light` docstring does not say.
- Thin facts: found by reading the code and by the E1 test; nothing is filed.

## 3. nfs-ganesha / cephadm: grace-table node name changes with the Ganesha version, so an upgrade leaves exports in grace

- Component: nfs-ganesha (rados grace backend, `ganesha-rados-grace`), cephadm's nfs service (ganesha.conf template).
- Symptom: after `ceph orch upgrade` from 20.2.4 (Ganesha 5.9) to 21.2.0 (Ganesha 9.16) NFS opens and reads hang and
  health stays OK. `ganesha-rados-grace dump` shows two keys for the one daemon: the old numeric `0` (flags `NE`) and
  the live `node0`. Ganesha 9.x prepends `node` to a numeric `nodeid`, and so does its `ganesha-rados-grace`, which
  therefore cannot name the old key (`remove 0` removes the live `node0`). The 5.9 daemon requests grace under `0`
  when it stops; nobody lifts it, and the new daemon logs nothing about it.
- Reproduction: `tests/upgrade.sh` with `NFS_STALE_GRACE=1` (CI legs `migrate` and `migrate-control`, the latter
  with upstream's images only), or by hand: create an NFS cluster and export on 20.2.4, upgrade to 21.2.0, run
  `ganesha-rados-grace --pool .nfs --ns <cluster> dump`.
- Workaround: the README's NFS grace step (remove the stale omap key with `rados`, then `ganesha-rados-grace start`).
- Suggested fix: Ganesha should treat a numeric `nodeid` the same in the daemon and the tool, or accept the old name
  and migrate the key on start; alternatively cephadm should pass a nodeid that does not change form across releases.
- Thin facts: this repo only tests the cross-version upgrade. Whether a plain redeploy at the same version (new daemon
  suffix, same rank) is affected is not tested; by the cause above it should not be, since the name is derived from the
  rank. The `nodeid` line cephadm writes (`CEPH { register_service = true; nodeid = "<rank>"; }`) is what we saw in
  ganesha.conf (`tests/upgrade.sh` prints it); we have not checked which side should change.

## 4. cephadm: stray-daemon check flags the nfs-ganesha service entry as `CEPHADM_STRAY_DAEMON`

- Component: cephadm mgr module (stray daemon check), nfs service template with `register_service = true`.
- Symptom: on 21.2.0, `ceph health detail` lists `CEPHADM_STRAY_DAEMON` with `stray daemon nfs-ganesha.nfs.<rank> on
  host <host>`, after every mgr start and then every 30 minutes, while the NFS cluster is up. Upstream's
  `quay.io/ceph/ceph:v21.2.0` does the same; Ceph main reverted the template change (ceph/ceph#69042), per the comment
  in `tests/lib.sh`.
- Cause (from our tests): cephadm writes `register_service = true` and `nodeid = "<rank>"` into ganesha.conf, so Ganesha
  9.x registers in the service map as `nfs-ganesha/nfs.<rank>`. The stray check compares service-map names with
  cephadm's daemon names `nfs.<cluster>.<rank>.<gen>.<host>.<suffix>` and never matches them.
- Reproduction: deploy an NFS cluster on a fresh v21.2.0 cluster, `ceph mgr fail`, wait for the orchestrator, then
  `ceph health detail` (`stray_check_now` in `tests/lib.sh`).
- Suggested fix: the revert in ceph/ceph#69042 for the release branch, or teach the stray check to map
  `nfs-ganesha.nfs.<rank>` to the nfs daemon of that rank.
- Thin facts: whether #69042 is backported to a 21.2.x release is not checked here. `tests/lib.sh` tolerates exactly
  this detail and fails when the warning stops appearing, so a fixed release is noticed.

## 5. nfs-ganesha V5.9: FSAL_RGW heap overflow when a cluster name is set

- Component: nfs-ganesha V5 branch, `src/FSAL/FSAL_RGW/main.c`.
- Symptom: loading an RGW export with a cluster name set (cephadm sets one) overflows a heap buffer. Under
  `_FORTIFY_SOURCE` it aborts ("buffer overflow detected", exit 134), e.g. on a SIGHUP export reload, and Ganesha
  crash-loops.
- Cause: the `--cluster=<name>` argv buffer is sized `strlen(cluster) + 8`, but `--cluster=` is 10 characters plus the
  NUL, so it needs `+ 11`.
- Fixed in 9.x (`+ 11`). Ours patches 5.9 in `nix/pkgs/nfs-ganesha.nix`. Suggested: backport the fix to the V5 branch.
- Thin facts: upstream's EL9 RPM probably carries the same bug but did not trip the check in our runs; not verified.

## 6. cephadm: OSD containers capture host NFS mounts through the `/rootfs` rbind

- Component: cephadm, `cephadmlib/daemons/ceph.py` (`mounts['/'] = '/rootfs'`).
- Symptom: an OSD started while the host has an NFS mount of the cluster's own Ganesha export holds a copy of that
  mount. If all OSDs restart at once (`ceph orch restart osd`), an exiting OSD's NFS client teardown
  (DESTROY_CLIENTID) waits on Ganesha, which waits on a RADOS write (its `rec-*` recovery object) to a PG that stays
  down until that OSD returns. The OSD container hangs in D state.
- With `min_size 2` pools (production default for size 3) we did not reproduce it (0/3, against 2/3 with size 2 and
  `min_size 1`).
- Suggested fix: mount `/rootfs` with a propagation or scope that excludes network filesystems, or document the
  hazard.
- Thin facts: why the upstream 20.2.3 to 20.2.4 control runs hung less often (0/4) than upstream to ours is a race of PG
  state, not established in detail. Upstream's image has the same mechanism.

## 7. cephadm: memory autotune computes an `osd_memory_target` below the option's minimum and keeps a stale value

- Component: mgr, cephadm, `autotune.py` (`MemoryAutotuner.tune`) and `serve.py` (`_autotune_host_memory`).
  `autotune.py` is the same in 20.2.5, 21.2.0 and main.
- Symptom: on a 15 GiB host with two mgrs, a mon, a crash daemon and three OSDs, autotune yields 549 MiB per OSD
  (`autotune_memory_target_ratio` 0.7; 4 GiB reserved per mgr). The mon rejects it (`Value '575699080' is below
  minimum 939524096`) and cephadm logs a warning on every pass. If an earlier pass, made while cephadm's daemon cache
  held fewer OSDs, set a larger value, that value stays: the rejected `config set` leaves it, and `config rm` only
  targets the `osd.N` entries. Which value a host ends up with depends on deploy timing.
- Seen in our CI on runners with about 15 GiB (`tests/cephadm.sh`, before it raised the ratio).
- Suggested fix: clamp to the option's minimum, or skip with a health warning and remove the host value, rather than
  issue a `config set` the mon will refuse.
- Thin facts: whether upstream intends the 4 GiB mgr reservation to apply to standby mgrs on a single host is not
  established.

## 8. ceph-csi: `find_extra_block_dev` picks a zram swap device, or a disk that backs the root

- Component: ceph-csi, `scripts/github-action-helper.sh` (`find_extra_block_dev`, used by `prepare_disk`).
- Symptom: it takes the first `disk` that is neither the boot nor the root partition's parent. On GitHub-hosted
  `ubuntu-24.04` runners whose root is a device-mapper copy-on-write over two NVMe disks, with a 3 GiB zram swap, that
  is `zram0`: Rook skips it (`Insufficient space (<5GB)`), the cluster gets no OSD and `deploy-rook` times out. Without
  zram the next pick would be the second NVMe under the root, which `prepare_disk` wipes.
- Suggested fix: exclude `zram*` and disks with holders (`/sys/block/<dev>/holders`), so those runners fall back to
  the iSCSI disk. `tests/e2e.sh` creates that disk itself on every runner and passes it as `BLOCK`.

## 9. Ceph mgr: the by-path link of a device is looked up by device id, in a map keyed by devname

- Component: mgr, `DaemonState::set_metadata` (`src/mgr/DaemonState.cc`). Same text in v20.2.5, v21.2.0 and main.
- Symptom: the OSD metadata `device_paths` (`sda=/dev/disk/by-path/...,sdb=...`, `get_device_metadata()` in
  `src/common/blkdev.cc`) is keyed by devname, like `device_ids`, but the mgr does `paths.find(std::string(id))`. It
  never matches, so `ceph device ls` always has path "" and cephadm's `{{ path or dev }}` (device light) always renders the
  kernel name from the OSD's last start. Of a multipath disk (two devnames, one id) only the first reaches the
  mgr, since `devices` and `devices_bypath` are maps keyed by id.
- Reproduction: `ceph osd metadata <id>` shows `device_paths` with a by-path link; `ceph device ls -f json` shows the
  location's `path` as "" (the V1 check of `nix/tests/ceph-host.nix`).
- Suggested fix: ceph-nix patch 0013: look the path up by devname, and keep the first devname of an id with its own path.
- Thin facts: found by reading the code; the effect is seen in the VM test. Nothing is filed.

## 10. nfs-ganesha: `ganesha-rados-grace` dies at exit (no `rados_shutdown`)

- Component: nfs-ganesha `src/tools/ganesha-rados-grace.c`; V5.9, V9.16 and V10.0 have the bug.
- Symptom: 0.5 % (ours) to 2.4 % (upstream's 21.2.2 image) of runs abort or segfault after their work is done:
  `std::bad_variant_access` ("std::get: wrong index for variant"), `std::out_of_range` (`map::at`), OpenSSL
  `HMAC_Init_ex`/`EVP_*Init_ex` failures, SIGSEGV. cephadm's NFS deploy runs the tool's `add`/`remove` and fails with it.
- Cause: `cluster_connect()` drops the `rados_t` and `main` returns without `rados_shutdown`, so librados' threads
  run on through libceph-common's static destruction and OpenSSL's atexit cleanup (e.g. `get_val<T>` finds no option
  once the global `ceph_options` is destroyed and `std::get` throws).
- Fixed upstream in b067d801 (2026-10-24, canonical/microceph#899), released from V15.10 on, not in V9.x. Ours
  carries it (5.9: a port) in `nix/pkgs/nfs-ganesha/`; `tests/cephadm.sh` checks 1600 dumps. Suggested: backport to
  V9 (and V5), the Ganesha versions Ceph 21.2 (20.2) ships.
- Thin facts: the frame-level backtrace is from the scratch CI run recorded in ceph-ops; Ceph itself could make
  `ceph_options` immortal, which would turn the missing shutdown into a harmless leak.
