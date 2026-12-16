# 20. Fix the PG-merge race in Ceph and retire merge-guard

Status: Accepted (2026-12)

## Context

On 2026-11-25 two PGs of a merging pool went premerge+peered (inactive) for 3+ hours. The mgr's `adjust_pgs` removed
identical upmaps from both PGs of the next merge pair and, one tick later, started the merge on PG stats from before
the removal (tracker 44684; ceph/ceph PR #34067 fixed only the single-upmap case). The OSD then waited in premerge for
the whole backfill, because it backs a merge off only for an undersized acting set, and a premerge PG with a full
acting set backfills at the lowest priority. Since then lhns/ceph-node-tools merge-guard (a timer on the mon hosts)
and osd-disk's holds have worked around it. Upstream main has no fix; it has the `nopgchange` skip in `adjust_pgs`
(5c6e53d3bf), in no release. Design and review: ceph-ops `analyses/merge-race-ceph-fix-design-2026-12-14.md`.

## Decision

Carry three patches on both tracks, as one list `mergeRaceFixes` in `patches/common/` (the same files apply to 20.2.5
and 21.2.0 with no fuzz):

- 0027: the `nopgchange` skip of 5c6e53d3bf (ceph/ceph#69112), so a frozen pool is left alone, pins included.
- 0028 (own): the mgr merges only when both PGs' stats match the current osdmap's up, acting and primaries. It compares
  placement, not epochs, so unrelated osdmap churn does not starve merges.
- 0029 (own): a premerge PG that would wait for backfill (undersized, or backfill targets) reports not ready, so the
  mon backs the merge off and the PG backfills while active. A per-interval latch keeps such an interval from also
  reporting ready (an OSD assert), and the OSD's "sent" bookkeeping no longer swallows the pair's next not-ready when
  source and target have different primaries (cleared with the target's interval, and pruned once the merge is no
  longer pending).

Tested by the VM test `pg-merge-race` on Tentacle, and on Umbrella since the Umbrella preparation (race, no starvation under snap churn and writes, `nopgchange`,
back-off, second back-off across two primaries, latch); the unpatched build reproduces the race. Rollout: the mgrs
first (0027/0028, standbys first), then the OSDs (0029) with the next OSD round. Once all mgrs and OSDs run them and
osd-disk manages its own freeze with native flags, merge-guard is removed from ceph-node-tools, ceph-hosts and
ansible-lhns. Not filed upstream yet (owner decision); 0028/0029 would be proposed with tracker 44684 as the reference.

## Consequences

- One Ceph rebuild per track; new releases `v20.2.5-<n>` and `v21.2.0-<n>`, then two daemon rounds (mgr, then OSD).
- 0028 and 0029 are own mgr and peering changes, carried until upstream has an equivalent; a Ceph bump that conflicts
  fails the build.
- A merge pair whose placement keeps changing waits; a pair that would need data never merges until it is clean in
  place. Merges no longer wait for a quiet cluster (merge-guard's release blockers).
- osd-disk owns `noautoscale`/`nopgchange` for its runs; a hard-killed run can leave a freeze, never an unsafe state.
- Accepted residual: an OSD of a merge pair flapping within one stats period can leave a premerge for the length of a
  log recovery (`needs_recovery()` as a back-off reason would loop on write-busy pools).
- The generic `force-backfill` remote-reservation issue is not fixed; an inactive PG of any cause is left to the
  inactive-PG alert and a runbook line.
