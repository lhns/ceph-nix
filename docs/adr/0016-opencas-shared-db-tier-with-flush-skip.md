# 16. Open-CAS as the shared DB tier, with flush-skip

Status: Proposed (2026-12)

Numbered 0016: 0014 and 0015 are taken by the open PRs #39 and #40.

## Context

Sizing a native BlueStore DB LV per HDD OSD and fitting all of them onto NVMe is the hardest part of the disk layout.
Open-CAS avoids it: one NVMe caches many HDDs, the DB stays on its HDD, and the NVMe space can be overcommitted. Two
costs of plain Open-CAS remained:

- Every flush also goes to the HDD, because the HDDs advertise a volatile write cache. That is half of
  `kv_commit_lat` on the cluster's nodes.
- OCF allocates cache metadata for every line at cache start, so 4 KiB lines cost about 1 % of the cache size in RAM
  (8.9 GiB for an 885 GiB cache).

Buffered writeback also reaches OCF as one 4 KiB request per page, which costs line locks and metadata writes.

## Decision

- One Open-CAS cache per PLP NVMe, shared by the DB and data cores of many HDD OSDs. The DB LV stays on the HDD, so
  disks stay movable between hosts. A single-NVMe host keeps its split of an NVMe OSD LV plus a cache LV.
- The mode is chosen per io class, not per cache: DB cores class 1 `wb`, colocated data cores `wt` with a small
  allocation, other data cores `pt`. A missing or wrong class entry then costs speed, never data. A DB class on a worn
  consumer NVMe runs `wt`.
- 64 KiB cache lines where the cache is on a PLP NVMe: the metadata shrinks to about 0.11 % of the cache size.
- We run the fork `lhns/open-cas-linux`. It adds flush-skip: a core flush is not forwarded to the HDD when no write
  has completed on that core since the last core flush. The counters are RAM-only and the on-disk format is unchanged.
  Skipping is a per-cache runtime switch. Mode.6 adds coalescing of contiguous bios before OCF.
- Hosts get Open-CAS from [opencas-nix](https://github.com/lhns/opencas-nix), a separate repository (ADR 0012). Nix owns
  the generated `opencas.conf` and the io-class files, and a switch never stops or restarts the units that load or
  stop caches. Mode, line size, cores and new caches change only by a manual command or a reboot.
- This supersedes the native DB LV approach.

## Consequences

- The costs that stay: every DB byte is written to the HDD eventually; reads that miss go to the HDD; an NVMe that dies
  with dirty lines takes its OSDs with it, and a single-NVMe host loses all of them; we carry a fork.
- Measured on the cluster: flush-skip cut `kv_commit_lat` by 40-80 % on most OSDs, and by up to 20x on single OSDs.
  The mode.6 coalescing raised the DB class OCF write requests on node-01 from 4 KiB to about 20-28 KiB and the data
  class from about 24 KiB to about 500 KiB, with no visible change in commit latency.
- The fork needs its own tests (pyocf with simulated power cuts, a kernel-module lab, Ceph on the real stack) before
  any change reaches a node, and its validation must be repeated on the kernel the NixOS hosts boot, which is newer
  than the el9 kernels it was validated on.
- A cache that does not load at boot leaves the raw HDD LVs visible with the same LVM headers. The hosts need a LVM
  filter that rejects the core HDDs, and OSDs must never be started on them.
