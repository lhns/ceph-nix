# 15. Carry upstream fixes the Tentacle release lacks

Status: Accepted (2026-12)

## Context

The Tentacle track builds a release tarball (20.2.5). Fixes that are merged upstream but not yet in a 20.2.x release
would otherwise wait for 20.2.6, and the cluster this image runs on hit two of them. Upstream's image has no such
patches, so each one is a deviation from it (ADR 0002).

## Decision

Tentacle applies these patches to the Ceph source (`nix/pkgs/ceph/patches/`, listed in `nix/pkgs/ceph/default.nix` as
`tentacleBackports`, added to nixpkgs' `ceph-src` patches). They reach the OSD, the mgr's cephadm module and the cephadm
of the image and of the host package (`nix/pkgs/cephadm.nix` is built from the same `ceph` output).

| Patch | Upstream | Why |
| --- | --- | --- |
| `0001-osd-snapmapper-purged-snaps-scrub` | ceph/ceph#72544, Tentacle backport #74456 (open); trackers 81592, 81798 | the purged-snaps scrub is O(M*P) and pins a core for hours; also misses strays when pool ids differ in digit count |
| `0002-cephadm-osd-redeploy-ok-to-stop` | ceph/ceph#71640, Tentacle backport #72033 (merged after 20.2.5); trackers 80399, 80804 | OSD redeploy/reconfig without `ok-to-stop`; needless bluestore-label keyring update |
| `0003-cephadm-crash-dir-owner` | ceph/ceph#66559 (in 21.2.0, no Tentacle backport); tracker 69590 | other daemons leave the crash directory with the wrong owner |
| `0004-cephadm-rotate-osd-mds-keys-only-if-insecure` | ceph/ceph#71810, Tentacle backport #72755 (merged after 20.2.5); trackers 81171, 81200 | an upgrade rotates every OSD/MDS key; now only daemons named in the `AUTH_INSECURE_SERVICE_KEY_TYPE` health detail. One guard of ours (`.get('checks', {})`), marked in the header |
| `0005-mds-rogue-reference-to-purging-inode` | ceph/ceph#73152, Tentacle backport #73861 (merged after 20.2.5); trackers 80206, 82843 | MDS abort `rogue reference to purging inode`: a partial dirfrag fetch advanced `snap_purged_thru`, a later full fetch loaded a stale snap dentry of a purging inode (hit in production during the 20.2.5 upgrade) |

Patches of our own, for defects found in production that have no upstream fix. Same mechanism and rules, with a unit
test of ours in each (run by `cephadm-pytest`; the header says how it fails without the patch):

| Patch | Upstream | Why |
| --- | --- | --- |
| `0006-cephadm-mgmt-gateway-nginx-temp-paths` | none found | the nginx workers cannot write `/var/lib/nginx/tmp`, so every request body over 16 KB fails with 500; temp paths moved to `/tmp` |
| `0007-cephadm-mgmt-gateway-open-internal-port` | none; the default 443/80 overlaps tracker 74015 / PR #66450 | the internal mTLS port 29443 and, without `port:`, 443/80 were not opened in the firewall |
| `0008-cephadm-mgmt-gateway-dashboard-upstream-retry` | none; related tracker 81766 | `max_fails=0` on the dashboard upstreams, `non_idempotent` retries and `proxy_read_timeout 300s`: 502 after an mgr failover, slow dashboard calls cut at 60 s |
| `0009-cephadm-osd-key-rotation-stop-timeout` | none | the OSD is stopped with `-t 120` before its bluestore label is rewritten (default 10 s kills it) |
| `0010-mgr-crash-post-nonempty-input` | none | `ceph crash post` without or with an empty `-i` file: `CLICheckNonemptyFileInput` like the other commands |
| `0011-cephadm-nfs-fence-removes-rgw-key` | none | fencing an old NFS daemon left its `client.nfs.<id>-rgw` key behind |

Rules:

- A patch is generated from the upstream commits (`git format-patch`, applied to a `v<version>` checkout), its header
  names the PR, commits, trackers, why we carry it, conflicts and when to drop it. Prefer a merged Tentacle backport;
  an open one only for a fix that matters in production, noted in the header.
- Each patch must apply to the exact tarball the track builds (`patch -p1`, no fuzz, no rejects).
- Tests: the upstream unit tests are part of the patches where upstream has them (0004 has none; 0005's is a teuthology test, not run here). CI builds with
  `WITH_TESTS=false`, so `unittest_scrubber_run` is not built or run. The `cephadm-pytest` job (ceph-nix #42) runs the
  cephadm and mgr cephadm unit tests on the patched source, which covers 0002, 0003, 0004 and 0006-0011 (the mgr suite also runs `tests/test_crash.py` for 0010). The functional tests
  (`tests/cephadm.sh`, VM tests) deploy with the patched cephadm and run OSDs with the patched code.
- Dropping: when a Ceph bump (`cephSource`) brings a 20.2.x release that contains a fix, remove its patch in the same
  change; a patch that no longer applies fails the build, which is the reminder.
- Release identity: patches change the `ceph-src` store path, so the next release is a new `v20.2.5-<n>` (ADR 0013).
- Umbrella: 21.2.0 has #66559, not #72544 or #71640. The Tentacle patches do not apply to it, and it carries none of these (the blkdev patch of ADR 0014 is the one patch both tracks carry).

## Consequences

- The Tentacle image differs from upstream's 20.2.5 in these fixes only; ADR 0002 lists them as accepted deviations.
- A new patch is a Ceph rebuild (about 2 h per track on a cold cache), as any source change.
- Running `unittest_scrubber_run` would need a `WITH_TESTS=true` build (a second Ceph build); not done.
