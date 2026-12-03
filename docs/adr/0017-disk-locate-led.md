# 17. Disk locate LED: identity by by-id link, time-bound idle blinker, two mgr patches

Status: Accepted (2026-12)

## Context

`ceph orch device light on|off` and the dashboard's identify button run, on the disk's host, a command in a short-lived
`cephadm shell` container. Most SATA disks have no LED control through libstoragemgmt, so `device-light` falls back to
blinking the activity LED by reading the disk, in a container service that must outlive that shell. The first version
named the blinker by a kernel name (`sdb`), ran until told to stop, exited on a read error (cephadm restarts it five
times, then the daemon fails), and trusted that a failed `orch` call meant no blinker. Reading Ceph 20.2.5, 21.2.0 and
main also showed:

- `DaemonState::set_metadata` looks the by-path link up by device id in `device_paths`, which is keyed by devname:
  `ceph device ls` always has path "", so `{{ path or dev }}` is always the kernel name from the OSD's last start.
- `light_on`/`light_off` never check the blink's result: a failed blink prints `None` and exits 0, the device stays in
  `ls-lights`, and a failed `off` clears it while the light keeps running. cephadm's error has no stderr of the command.
- cephadm keeps the `deleted` mark of a spec applied again under the same service name, so an `on` right after an `off`
  would be purged.
- `cephadm shell`'s `/dev` has the device nodes but not udev's links (podman's privileged `/dev` is synthetic).

## Decision

- Identity of a disk is one name in `/dev/disk/by-id` that resolves to it (preference `ata-`, `scsi-S`, `virtio-`,
  `usb-`, `wwn-`, ...), never a kernel name. The blinker (`blink-disk`) opens that link at every burst, so a disk that
  gets another name is followed and one that vanished is noticed. A disk without a link, and NVMe, get no fallback.
  `device-light` finds the links in a second mount of the host's devtmpfs (one shared instance).
- TARGET is any block device or link to one; partitions, LVs, Open CAS and md resolve to the one disk below, a multipath
  disk to its map (`lsmcli` gets the legs, one success is enough). A TARGET over several disks is refused.
- The blinker has an absolute deadline (`BLINK_UNTIL`, `--minutes`, default 30) and, when it is over, on any read
  error or without the disk, it idles until TERM instead of exiting: no systemd restart loop, no failed daemon.
- Each `on` replaces the blinker under a new service name (`blink-<id>-<unique>`); `off` finds blinkers by identity or
  by the TARGET it was started with (also the first version's `BLINK_DEV`); `off --all [HOST]` is the way out. cephadm's
  state is read from the mon store with one `config-key dump` call; when that fails, `on` and `off` fail without
  changing anything instead of assuming that no blinker exists.
- Two own patches for both tracks (ADR 0015's rules): 0013 looks the by-path link up by devname (the first leg of a
  multipath id wins, with its own path); 0014 makes `light on|off` raise the blink's error, keep the set of lit devices
  true (`off --force` still clears it) and put the command's stderr in cephadm's error. Both are rollback-safe: only the
  mgr's in-memory index changes, and the `active_devices` store format is unchanged.
- The patches are not needed for the fallback to work: without 0013 the mgr passes kernel names and `device-light` takes
  those. They make `ceph device light` report failures and pass stable names.

## Consequences

- A kernel rename of a blinking disk is harmless; a disk swapped into the same slot while the old OSD still exists is
  the one that blinks (the template has no device id). Not fixed here; passing the devid and refusing on a serial
  mismatch would need a third patch.
- The fallback needs an admin keyring in `cephadm shell` on the disk's host (the `_admin` label). `--minutes` bounds only
  the activity-LED blinker; a native `lsmcli` LED stays on until `off`.
- Upstream's `mgr/cephadm/<host>/blink_device_light_cmd` is shadowed by the global key (template.py reads the global key
  first); `device-light install` sets the global key.
- Before an image change (upgrade or rollback) no light may be on, and for a rollback the order matters: `off --all` per
  host while our image is present, then `ceph config-key rm mgr/cephadm/blink_device_light_cmd`, then the image change
  (the key points into our image and the blinker specs pin it); `device-light install` after moving to ours. The README
  has the steps.
- Known limitation of patch 0014: when a light spans several locations (one device id on several hosts) and the blink
  succeeds on one host and fails on another, `forall_hosts` raises the failure, and a failed `on` then drops the
  device from the set although one light is on. `ceph device light off` removes all of them. Not handled, to keep the
  patch small; a device has one location in practice.
- A non-forced `off` for an unreachable host or a vanished disk now fails and keeps `DEVICE_IDENT_ON` until `--force`
  (before, it cleared the set and printed `None`).
- Two more patches to carry: a Ceph rebuild per track, and a new release identity (ADR 0013). Drop them when a release
  contains equivalent fixes.
