# 16. Open-CAS as the shared DB tier, with flush-skip

Status: Proposed (2026-12), updated 2026-12-10

## Context

Sizing a native BlueStore DB LV per HDD OSD and fitting all of them onto NVMe is the hardest part of the disk layout.
Open-CAS avoids it: one NVMe caches many HDDs, the DB stays on its HDD, and the NVMe space can be overcommitted. Three
costs of plain Open-CAS remained:

- Every flush also goes to the HDD, because the HDDs advertise a volatile write cache. That is half of
  `kv_commit_lat` on the cluster's nodes.
- OCF allocates cache metadata for every line at cache start: about 41 B per 4 KiB line, 1 % of the cache size in RAM
  (8.9 GiB for an 885 GiB cache, ~86 GiB cluster-wide before 2026-11-19).
- A read miss holds the line's write lock through its HDD read and backfill, so the 8 KiB compressed BlueStore blobs
  of a 64 KiB line are read one after another: write-through read misses cost 5.6-7.6x the HDD's await in production
  (8.7x by ms per object in the lab), for 0.3-5 % data-core hits in a 5-minute sample
  (`opencas-wt-read-miss-2026-12-09.md`, `opencas-waiter-combine-2026-12-09.md`).

Buffered writeback also reaches OCF as one 4 KiB request per page, which costs line locks and metadata writes.

## Decision

- One Open-CAS cache per NVMe, shared by the DB and data cores of many HDD OSDs; PLP NVMe preferred. The DB LV stays
  on the HDD, so disks stay movable between hosts. Exception: the OSDs built without a DB LV (osd.8, 18, 21, 27, 30)
  keep their DB on a host-local virtual disk, also on NVMe, behind a core in class 3 `pt`; a DB on the HDD would have
  meant repartitioning it. These disks are not movable between hosts like the others. A single-NVMe host keeps its
  split of an NVMe OSD LV plus a cache LV.
- The mode is chosen per io class, not per cache: DB cores class 1 `wb`; data cores class 0 `pt` on every cache since
  2026-12-09, and the SSD data cores (class 4, node-05) `pt` too; colocated data cores (class 2) default to `wt`
  with a small allocation. A missing or wrong class entry then costs speed, never data. Pass-through reads run at
  1.0-1.4x the HDD on most cores (`opencas-wt-read-miss-2026-12-09.md`, "P1 rollout").
- A worn consumer NVMe gets no special DB mode: class 1 stays `wb` (node-04 cache 2, a 980 PRO at 255 % rated wear,
  to be swapped). The per-cache switch to class 1 `wt` (`opencas_ioclass_wt_caches`, ansible-lhns) is set on none.
- 64 KiB cache lines on every cache (since 2026-11-19), for RAM: 71.5 B per line, about 0.11 % of the cache size
  (`opencas-lock-granularity-2026-12-10.md`). They are what made write-through reads slow; `pt` sidesteps that.
- The CephFS data pools (archive, userdata, appdata, appdata-fast) have `compression_min_blob_size` 65536 since
  2026-12-09 (new writes only), for 8x fewer read requests per object. RBD pools stay at 8 KiB.
- We run the fork `lhns/open-cas-linux`, now `v26.03.3+mode.7` on every node. It adds flush-skip: a core flush is not
  forwarded to the HDD when no write has completed on that core since the last core flush. The counters are RAM-only
  and the on-disk format is unchanged; skipping is a per-cache runtime switch. Mode.6 coalesces contiguous bios before
  OCF; mode.7 flushes the queue thread's plug before a reschedule, which fixes a deadlock of that plug with `wbt_wait`
  (`opencas-wbt-hang-2026-12-04.md`).
- Hosts get Open-CAS from [opencas-nix](https://github.com/lhns/opencas-nix), a separate repository (ADR 0012). Nix owns
  the generated `opencas.conf` and the io-class files, and a switch never stops or restarts the units that load or
  stop caches. Mode, line size, cores and new caches change only by a manual command or a reboot.
- This supersedes the native DB LV approach.

Not decided: read caching on the data cores. It could return through the shared read-miss lock prototype
(`opencas-shared-read-lock-2026-12-10.md`: lab only, a hit-vs-failing-backfill data bug found and fixed in round 3,
not merged or tagged) or through 4 KiB lines (metadata 1.0 % of the cache instead of 0.11 %). Per-class read
promotion ("e3", `opencas-read-promotion-patch-2026-12-09.md`) and combining waiting misses
(`opencas-waiter-combine-2026-12-09.md`) are parked.

## Consequences

- The costs that stay: every DB byte is written to the HDD eventually; data reads always go to the HDD; an NVMe that
  dies with dirty lines takes its OSDs with it, and a single-NVMe host loses all of them; we carry a fork.
- Measured on the cluster: flush-skip cut `kv_commit_lat` by 40-80 % on most OSDs, and by up to 20x on single OSDs.
  The mode.6 coalescing raised the DB class OCF write requests on node-01 from 4 KiB to about 20-28 KiB and the data
  class from about 24 KiB to about 500 KiB, with no visible change in commit latency.
- Consumer NVMe is a weak cache device, which is why PLP is preferred: the 980 PRO firmware 5B2QGXA7 makes each
  discard take ~10 ms, so BlueStore discard is off on osd.13 and osd.33 (`nvme-discard-queue-2026-12-08.md`), and
  five consumer NVMe OSDs (osd.2, 24, 25, 33, 40) report SMART health FAILED (`hdd-cold-read-latency-2026-12-09.md`).
- The fork needs its own tests (pyocf with simulated power cuts, a kernel-module lab, Ceph on the real stack) before
  any change reaches a node, and its validation must be repeated on the kernel the NixOS hosts boot, which is newer
  than the el9 kernels it was validated on.
- A cache that does not load at boot leaves the raw HDD LVs visible with the same LVM headers. The hosts need a LVM
  filter that rejects the core HDDs, and OSDs must never be started on them.

The analyses named are in the ops repository's `analyses/`.
