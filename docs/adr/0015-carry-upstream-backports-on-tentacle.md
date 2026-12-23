# 15. Carry upstream fixes and own patches the Ceph releases lack

Status: Accepted (2026-12)

## Context

The Tentacle track builds a release tarball (20.2.5). Fixes that are merged upstream but not yet in a 20.2.x release
would otherwise wait for 20.2.6, and the cluster this image runs on hit two of them. Upstream's image has no such
patches, so each one is a deviation from it (ADR 0002).

## Decision

Both tracks apply patches to the Ceph source (`ceph-src`, added to nixpkgs' patches, so they reach the OSD, the mgr's
cephadm module and the cephadm of the image and of the host package: `nix/pkgs/cephadm.nix` is built from the same
`ceph` output). The lists are in `nix/pkgs/ceph/default.nix`, the files in `nix/pkgs/ceph/patches/`, whose folder
says where a file applies: `common/` unchanged on both tracks, `tentacle/` and `umbrella/` on that track only. An
Umbrella variant keeps its Tentacle file's name; moving a file between folders keeps its name, so it does not change
the build (the store path of a patch is its content and base name).

- Tentacle: `tentacleBackports` (0001-0005, 0018-0023, 0026, 0034 and 0037, the upstream fixes; 0006-0012 and 0024 own), `deviceLightPatches` (0013,
  0014) and `cephadmUpgradeFixes` (0015-0017, 0039).
- Umbrella: `umbrellaBackports` (0001, 0005-0012, 0018-0022, 0024, 0026, 0031-0035, 0037, 0038, 0040, 0041 and 0043, what 21.2.0 still lacks, with the
  variants in `patches/umbrella/`; 0031-0033 and 0035 are Umbrella-only fixes from upstream's `umbrella` branch (0031 also carries the open backport #73852), 0038 an
  Umbrella-only open backport, 0040 an Umbrella-only fix from the `umbrella` branch, 0041 an Umbrella-only fix from main, 0043 an Umbrella-only open backport, 0034
  and 0037 are the Umbrella files of fixes Tentacle carries too: the BlueFS fix and the unit.meta ports fix), then the same
  `deviceLightPatches` and `cephadmUpgradeFixes` as Tentacle.
- Both: `mgrPrometheusFixes` (0030), after `cephadmUpgradeFixes`, the same file on both tracks.
- Both: `dashboardChartFixes` (0042), after `mgrPrometheusFixes`, the same file on both tracks; with the postPatch
  `dashboardChartBundle`, because the dashboard of the tarball is prebuilt.
- Both: `common/0025-blkdev-stacked-devices.patch` (ADR 0014, `common.nix`), applied first. The numbers only name the
  files; the lists define the order.
- Both, after it: `mergeRaceFixes` (0027-0029, ADR 0020), the same files on both tracks; their rows are in their own
  section below.
- Both, last: `splitRaceFixes` (0036), the same file on both tracks; its rows are in their own section below.

The Tentacle tables follow (the patches carried from upstream, then our own); the Umbrella table is further down.

| Patch | Upstream | Why |
| --- | --- | --- |
| `0001-osd-snapmapper-purged-snaps-scrub` | ceph/ceph#72544, Tentacle backport #74456 (open), Umbrella backport #74289 (open); trackers 81592, 81798 | the purged-snaps scrub is O(M*P) and pins a core for hours; also misses strays when pool ids differ in digit count |
| `0002-cephadm-osd-redeploy-ok-to-stop` | ceph/ceph#71640, Tentacle backport #72033 (merged after 20.2.5); trackers 80399, 80804 | OSD redeploy/reconfig without `ok-to-stop`; needless bluestore-label keyring update |
| `0003-cephadm-crash-dir-owner` | ceph/ceph#66559 (in 21.2.0, no Tentacle backport); tracker 69590 | other daemons leave the crash directory with the wrong owner |
| `0004-cephadm-rotate-osd-mds-keys-only-if-insecure` | ceph/ceph#71810, Tentacle backport #72755 (merged after 20.2.5); trackers 81171, 81200 | an upgrade rotates every OSD/MDS key; now only daemons named in the `AUTH_INSECURE_SERVICE_KEY_TYPE` health detail. One guard of ours (`.get('checks', {})`), marked in the header |
| `0005-mds-rogue-reference-to-purging-inode` | ceph/ceph#73152, Tentacle backport #73861 (merged after 20.2.5); trackers 80206, 82843 | MDS abort `rogue reference to purging inode`: a partial dirfrag fetch advanced `snap_purged_thru`, a later full fetch loaded a stale snap dentry of a purging inode (hit in production during the 20.2.5 upgrade) |
| `0018-mds-dont-cow-unreferenced-old-inode` | ceph/ceph#72447 commit 6719313b4717, **open** RFC against main (one approval, no backport); trackers 67102, 76455. Tentacle: a port (20.2.5 lacks #62682) | every snapshot create/delete cowed an old_inode on each ancestor's next update, referenced or not; / and ~mdsN are pruned only on store, which a busy MDS never does (production root 122k entries, ~59 MB per journal event). Test: `tests/cephadm.sh` (old_inodes of / after snapshot churn, snapshots of / and a subdirectory read back; ~mds0 is printed but covered by source reading only: its realm is empty, so after the patch it never cows, and it stayed at 0 unpatched) |
| `0019-mds-flush-log-when-file-update-blocks-others` | ceph/ceph#73192 commits 7f6464e82f82 and 4c5912d2b1e5 (PR head 4c5912d2b1e5), **open** against main (no backport); tracker 82218, also covers 83641 (#74245's case) | a file update (cap release with dirty=0 and max_size to 0, a buffered write's size update) held the filelock wrlock and an auth pin until the MDS tick's journal flush, so another client's `stat`/open, a freeze or a replica's rdlock request waited up to 5 s; now the log is flushed when a wrlocked lock is unstable with waiters, the inode is freezing, or the client still wants held-back caps. Test: the VM test `nix/tests/cephfs-stat-stall.nix` (`test-cephfs-stat-stall`, in vm-tests; the PR's are teuthology and not carried, the second commit is left out): one client leaves 20 MB dirty, another stats the files after 10 s idle. At the default 5 s tick the worst stat took 5.00 s unpatched and 0.037 s patched (sum 23.8 s vs 0.63 s; journal flushes 19 vs 64), run 48097856362; the test fails at 1.0 s or more. Drop when #73192 or the equivalent of #74245 is in a release we pick up |
| `0020-osd-scrub-restore-failed-target-before-requeue` | ceph/ceph#73698 commit c023110b001d (PR head c023110b001d), **open** against main (no backport; changes requested by ronen-fr on the first head, since addressed by the author, no re-review); tracker 79134 | a scrub whose replica reservation is rejected was requeued at 2106-02-07: the 30 s retry delay was added to a target that start_scrub_session() had already reset to `utime_t::max()`, so the PG was not scrubbed again at that level until an operator command, config change or primary change. Now the saved target is merged back before the penalized requeue. Test: none carried (the PR's commit 1 is a standalone shell test, `osd-scrub-test.sh`; the build runs no OSD tests). Drop when #73698 is in a release we pick up |
| `0021-osd-scrub-send-real-reservation-nonce-in-grant` | ceph/ceph commit 230962e87818 (#70150, merged to main 2026-08-06), tentacle backport tracker 79103 (no backport PR found); tracker 78202 | the replica built the reservation grant after zeroing `pending_reservation_nonce`, so it always carried nonce 0, exempt from the primary's staleness check; a late grant could be accepted and over-subscribe the replica's slots. One line, the commit unchanged. Test: none (the PR has none). Drop when a backport is in a release of the track we pick up |
| `0022-cephadm-mgmt-gateway-dashboard-upstreams-by-ip` | ceph/ceph#70137 commit 33eacfc6e29f (merged to main 2026-10-19), Tentacle backport #73006 (open, commit 0d9ec5fbaabe, unchanged); trackers 77782, 82008 | `get_dashboard_endpoints()` built the mgmt-gateway `dashboard_servers` upstream from `get_fqdn()`: on a host whose resolver does not send single-label names to DNS (NixOS, systemd-resolved) nginx fails with `host not found in upstream "ceph-mgr-03:8443"`. Now `dd.ip` or the inventory address, like the other upstream pools (the backport also takes the dashboard's `server_addr` when it is set to a real address). Test: the backport's `test_dashboard_endpoints_use_inventory_ips` in `tests/test_services.py` |
| `0023-cephadm-prometheus-sd-mgr-target-by-ip` | ceph/ceph#67339 commit 737f30f12c4764 (merged to main 2026-04-09, in 21.2.0), no Tentacle backport PR found; tracker 74658. A port: 20.2.5 has the file at `cephadm/service_discovery.py` (`services/` later) | `prometheus_sd_config()` returned the active mgr as `get_fqdn(host):port`; a Prometheus host that cannot resolve short names had the `ceph` target down (`lookup ceph-mgr-03 on 127.0.0.53:53: no such host`). Now the mgr's `dd.ip` or inventory address. Tests: the commit's two in `tests/test_service_discovery.py` |
| `0026-mon-retry-pings-to-dead-peers` | ceph/ceph#72713 (main, commits d1b03e9ae140 and f9d2e74d79d4, merged 2026-10-27, not in 21.2.0), Tentacle backport #73168 (open, commits 6a438466941e and 970551b622eb, unchanged); trackers 79814, 82188 | after one missed ping reply a mon marks the peer dead and `Elector::dead_ping()` never pings it again; only an inbound ping, election or probe re-arms it, so a lost ping leaves two peons "dead" both ways and MON_NETSPLIT raised until the next election (production, mgr-01/mgr-03, 2026-12-11 to 12-14). Now one ping per dead peer per `mon_elector_ping_timeout` (2 s); no new message or feature bit, an unpatched peer re-arms on the ping. Test: upstream's unit tests are in the patch, not built (`WITH_TESTS=false`); no VM test (a 10 s split of two peons heals on 20.2.5 too, the queued ping is delivered). Drop when #73168 is in a 20.2.x release we pick up |
| `0034-bluefs-log-seq-reservation` | ceph/ceph#71593 (Tentacle backport, merged 2026-12-15, after 20.2.5; commits 0a39998dae3, e2cfcac5721 and two cleanups, unchanged); tracker 79068 | the BlueFS log seq race since v19: an fsync'd file update can miss the BlueFS log, and the OSD then fails to start with a corrupt RocksDB sstable. Drop when a 20.2.x release has #71593 |
| `0037-cephadm-reconfig-unit-meta-ports` | ceph/ceph#69043 commit 1966b0c917 (merged to main 2026-06-30), no Tentacle backport PR found; Umbrella has #71866; tracker 76565. A port: 20.2.5 lacks `tests/services/` and the `prepare_create()` replacement of the carried-over ports (ceph/ceph#68915, tracker 76564, in 21.2.0), which the port takes with it | `cephadm deploy --reconfig` opened new ports in the firewall but never wrote them to the daemon's `unit.meta` (`ports` was written at the first deploy only), and the mgr's ports were not reconfigured when a module was enabled or disabled. A host that rebuilds its open ports from `unit.meta` at boot (a host-side firewalld shim) lost the ports a reconfig had opened. The mgr service now stores `port:N`/`sd_port:N` as dependencies (so the serve loop reconfigures it when a module's port changes), the reconfig writes `ports` to `unit.meta`, the cached mgr ports follow. Tests: the upstream ones, in the new `tests/test_mgr_ports.py`, and ours for the `unit.meta` write (`test_reconfig_updates_unit_meta_ports` in `src/cephadm/tests/test_deploy.py`, also on Umbrella; upstream has none). Drop when a 20.2.x release has a backport of #69043 |

Patches of our own, for defects found in production that have no upstream fix. Same mechanism and rules, with a unit
test of ours in each of 0006-0011, 0014-0017, 0024, 0030 and 0039 (run by `cephadm-pytest`; the header says how it fails without the patch).
0012's test is C++ and not built (`WITH_TESTS=false`); 0013 has none (the ceph-host VM test checks it):

| Patch | Upstream | Why |
| --- | --- | --- |
| `0006-cephadm-mgmt-gateway-nginx-temp-paths` | none found | the nginx workers cannot write `/var/lib/nginx/tmp`, so every request body over 16 KB fails with 500; temp paths moved to `/tmp` |
| `0007-cephadm-mgmt-gateway-open-internal-port` | none; the default 443/80 overlaps tracker 74015 / PR #66450 | the internal mTLS port 29443 and, without `port:`, 443/80 were not opened in the firewall |
| `0008-cephadm-mgmt-gateway-dashboard-upstream-retry` | none; related tracker 81766 | `max_fails=0` on the dashboard upstreams, `non_idempotent` retries and `proxy_read_timeout 300s`: 502 after an mgr failover, slow dashboard calls cut at 60 s |
| `0009-cephadm-osd-key-rotation-stop-timeout` | none | the OSD is stopped with `-t 120` before its bluestore label is rewritten (default 10 s kills it) |
| `0010-mgr-crash-post-nonempty-input` | none | `ceph crash post` without or with an empty `-i` file: `CLICheckNonemptyFileInput` like the other commands |
| `0011-cephadm-nfs-fence-removes-rgw-key` | none | fencing an old NFS daemon left its `client.nfs.<id>-rgw` key behind |
| `0012-exporter-skip-only-mgr-daemon-sockets` | none (not in official Ceph; same code in reef, squid, main); report drafted, not filed | ceph-exporter skips every admin socket whose name contains `mgr`, so on hosts named `ceph-mgr-01..03` it exports no mon/MDS/RGW counters; now only mgr daemons' sockets are skipped. C++ unit test (`Exporter.UpdateSocketsNameContainsMgr`), not built in CI (`WITH_TESTS=false`) |
| `0013-mgr-device-path-by-devname` | none; same code in 20.2.5, 21.2.0 and main (both tracks) | the mgr looked the by-path link up by device id in an OSD metadata key that is keyed by devname: `ceph device ls` always had path "", and device light always rendered the kernel name. See ADR 0017 |
| `0014-mgr-device-light-errors` | none; same code in 20.2.5, 21.2.0 and main (both tracks) | `ceph device light on\|off` printed `None` and exit 0 when the blink failed, left the device lit in the set, and a failed `off` cleared it while the light kept running. See ADR 0017 |
| `0015-cephadm-redact-keys-in-deploy-log` | none found (2026-12) | `cephadm deploy-from` logged the whole deploy config at debug level, so the daemon keyring with its cephx key went to `/var/log/ceph/cephadm.log` on every deploy; `key = ...` and secret-named fields are now `<redacted>` |
| `0016-cephadm-upgrade-limit-within-batch` | none; ceph/ceph#74751 (open, tracker 77093) fixes only the count lost across an mgr respawn | `upgrade start --limit 1` redeployed a whole `ok-to-stop` batch (9 OSDs, "limited to 1 daemons (-8 remaining)"): the limit was checked before the redeploy loop, not within it. The list is cut at the first daemon over the limit; redeploy-only entries do not count |
| `0017-cephadm-rotate-mgr-mon-keys-only-if-insecure` | none found; the OSD/MDS equivalent is 0004 (#71810) | every `upgrade start` rotated the mgr keys and the shared mon key and restarted all mgrs and mons once the mons were on the target image (its done-list lives in the upgrade state). Now only entities named by `AUTH_INSECURE_SERVICE_KEY_TYPE` (`mgr.<id>`, `mon.`) are rotated and redeployed; the cipher step is unchanged |
| `0039-cephadm-upgrade-cpu-check-reads-image-label` | none; no upstream image or PR declares its CPU level (21.2.0 and main, 2026-12) | the upgrade check refused 21.x on hosts below x86-64-v3, right for upstream's images but not for ours, built for x86-64-v2; the only way through was turning the check off. The image declares its level in the label `CEPH_MIN_X86_64_ISA_LEVEL`, which replaces the per-release table; no label keeps the table, a malformed one refuses. No new option |
| `0024-cephadm-monitoring-peers-and-urls-by-ip` | none found (2026-12); upstream main still uses `get_fqdn()` for the alertmanager peers and the Loki URLs. ceph/ceph#74220 (open) changes the prometheus SD URLs in `prometheus.yml`, not these | the monitoring stack named peers by `get_fqdn()`: the alertmanager cluster peers (`--cluster.peer`, an argument in `unit.run`), the Grafana Loki datasource, promtail's Loki client and the stored/recomputed dashboard API URLs of Grafana, Alertmanager and Prometheus, plus the snmp-gateway URLs, now use `dd.ip` or the inventory address (IPv6 bracketed by `build_url`). Each store/compare pair of the dashboard URLs is changed on both sides. Not changed: `domain` and every `host_fqdn(s)` for certificates, `get_dashboard_urls()`, `get_fqdn()` itself. Test: `tests/test_monitoring_ip_addrs.py` plus the updated expectations of the existing tests |
| `0025-blkdev-stacked-devices` | none; not filed upstream (owner decision, ADR 0014); dm-only logic from ceph/ceph#25672 | `get_raw_devices()` followed `slaves` only through `dm-*`, so an OSD on Open-CAS, md or bcache reported no `device_ids` and was missing from `ceph device ls` and the SMART scrape. Applied first on both tracks (`common.nix`); a plain commit-message patch without a `#` header, its own ADR carries the details |
| `0030-mgr-prometheus-restart-engine-only-on-own-settings` | none found (2026-12; main's serve loop is the same). Tracker 83362 (open, target v20.2.6, no PR) reports it for dashboard logins and suggests this fix; not filed by us (a tracker text is drafted in the PR that added the patch) | `config_notify()` comes for any mgr or global option of any module and when the mgr's mon session re-delivers its config; the serve loop restarted the HTTP engine on each, so `/metrics` was down about 20 s 1-2 times a day (balancer, dashboard, `container_image`, mon elections) and snaptrim-guard went blind. Now it restarts only when what the engine was started with differs: `server_addr`, `server_port`, `scrape_interval`, `stale_cache_strategy`, the scheme from `orch get-security-config` (re-read on every notification, so the mgmt-gateway switch to https still restarts it) and the cephadm root CA (each `generate-certificates` call issues a new certificate, so the CA identifies it). The scrape options are now reread on each start, so their restart applies them. Test: `tests/test_prometheus_engine_restart.py` (cephadm-pytest; its serve-loop test fails without the patch) and the ceph-host VM test (both tracks: `mgr/balancer/mode` keeps the engine, `mgr/prometheus/server_port` moves it). Drop when a release of the track restarts the engine only for its own settings (ceph/ceph#74288, open, only stops the dashboard login's option write) |
| `0042-dashboard-area-chart-time-axis-ends-at-the-data` | none found (2026-12); main's `area-chart.component.ts` has the same options | the Overview > Performance charts (Carbon line charts) drew their time axis an hour (on a 6 h span) past the first and last point on each side: `timeScale.addSpaceOnEdges` defaults to 1 (measured: 08:40-14:40 data on 07:40-15:40). Now 0, for every `cd-area-chart` of type line. The tarball's dashboard is prebuilt (ADR 0002), so the same edit is made in the minified bundle of every locale by `dashboardChartBundle` (`default.nix`; the build fails if a locale lacks the code to edit) besides the source patch. Tests: the component's jest spec in the patch (not run by CI), and the ceph-host VM test checks every locale's bundle in the package |

Umbrella (21.2.0), per patch:

| Patch | Umbrella | Why |
|---|---|---|
| 0001 | yes, upstream backport | #72544 is not in 21.2.0, whose `Scrubber::run()` has the same per-mapping-key `omap_iterate` over purged_snaps. Upstream's Umbrella backport #74289 (commit 0893ea4b, unchanged in `patches/umbrella/`) applies; its code hunks equal main's commit, Tentacle's file differs in `assert` vs `ceph_assert` context only |
| 0002 | no | in 21.2.0 (Umbrella backport #72032: the `ok-to-stop` check in `serve.py`, the label keyring change in `cephadm`) |
| 0003 | no | in 21.2.0 (#66559) |
| 0004 | no | in 21.2.0 (#71810, Umbrella backport #72240); only our `.get('checks', {})` guard is missing, not carried |
| 0005 | yes | applies, not in 21.2.0 |
| 0006, 0008, 0011 | yes, variants | the bugs are in 21.2.0's templates and `fence()`; the tests live in `tests/services/test_mgmt_gateway.py` and `test_nfs.py` |
| 0007 | yes, variant | 21.2.0 opens only the external port (default 443, also without ssl where nginx listens on 80). Same `get_port_start()` as Tentacle; the variant updates 21.2.0's own expectations in `tests/services/test_mgmt_gateway.py` (`tcp_ports`/`ports` of the render tests and of the default-port test) to `[external, 29443]` |
| 0009 | yes | applies (offset only); the 10 s stop is in 21.2.0 |
| 0010 | yes | `do_post` has no input check in 21.2.0; the decorator hunk is a one-line replacement so it applies to both |
| 0012 | yes | the `mgr` substring check is in 21.2.0's exporter; the include hunk is a one-line replacement so it applies to both |
| 0013, 0014 | yes | the mgr code is the same in 21.2.0 (offsets only); both apply unchanged to both tracks (ADR 0017) |
| 0015 | yes | the log line and `context_getters.py` are the same in 21.2.0 (offsets only); applies unchanged |
| 0016 | yes | the cut is made at the start of `_upgrade_daemons`, which is the same in 21.2.0; `_to_upgrade` differs there (`ok-to-upgrade` batches) but is not touched, so the cap covers those batches too |
| 0017 | yes | `_rotate_mgr_mon_auth_keys` is the same in 21.2.0 (offsets only); 21.2.0 has no `.get('checks', {})` guard, so the patch reads the health check with its own `or {}` |
| 0039 | yes | the same code in 21.2.0 apart from context; the `upgrade.py` hunks have two lines of context so one file applies to both |
| 0018 | yes, upstream commit | 21.2.0 has the same cow (#62682's option defaults to the old behaviour); the commit applies unchanged (offset only) in `patches/umbrella/`, Tentacle's file is the port |
| 0019 | yes | #73192 is open (against main), not in 21.2.0; `_do_cap_update()`, `check_inode_max_size()` and `handle_reqrdlock()` are the same there. Applies unchanged (offsets only). The stat-stall VM test runs on Tentacle only |
| 0020 | yes | #73698 is open (against main), not in 21.2.0, whose `flag_reservations_failure()` requeues the wiped target the same way. Applies unchanged (offset only) |
| 0021 | yes | 230962e87818 is not in 21.2.0 (merged to main after the branch; no Umbrella backport PR found, 2026-12): the grant still sends the zeroed nonce. Applies unchanged (offset only) |
| 0022 | yes, variant | #73004 (Umbrella backport, open) applies to 21.2.0 code; the test import differs there (the test lives in `tests/services/test_mgmt_gateway.py`, which has no `cephadmservice` import), so the import line is added by hand |
| 0023 | no | in 21.2.0 (#67339; the code is `services/service_discovery.py`) |
| 0024 | yes, variant | the same call sites; 21.2.0 has one more Loki site (the Alloy service's Loki client) and keeps its monitoring tests in `tests/services/test_monitoring.py` |
| 0025 | yes | applies unchanged to both tracks (ADR 0014); applied first from `common.nix` |
| 0026 | yes, upstream backport | #72713 is not in 21.2.0 (merged to main after the branch), whose `dead_ping()` is the same. Upstream's Umbrella backport #73167 (open, tracker 82189, commits 774d70a20aab and 32fea4b82fbb, unchanged in `patches/umbrella/`) applies with no offset; its code hunks equal Tentacle's, the test_election.cc include context differs, so the Tentacle file does not apply without fuzz |
| 0030 | yes | `config_notify()` and the serve loop are the same in 21.2.0 (offsets only; the hunk around `config_notify()` keeps 21.2.0's different next method out of its context), so the same file applies with no fuzz |
| 0031 | yes, upstream backport | Umbrella only: #71980 (merged on `umbrella` after 21.2.0; main's 94103bba51a8, tracker 79515) and #73852 (open Umbrella backport of main's a78e2f89211c, #73193, merged to main 2026-11-13; tracker 81777, backport tracker 83143), combined into one diff against 21.2.0 (#73852 is written on top of #71980 and rewrites its `do_op()` and `on_coroutine_complete()` parts, so two patches would stack). 21.2.0 runs a CALL op on a pool with `allow_ec_optimizations` (our CephFS archive data pool has the flag) as a boost coroutine with a 128 KiB malloc'd stack; 20.2.5 has no coroutine path. #71980: the coroutine reset its own resumer, and a read completion resumed a token that `on_change()` had freed (crash or corruption on an interval change under a CLS call). #73852: `on_coroutine_complete()` drops the last reference from inside the coroutine, boost never unwinds it, and every op that ends without yielding (ENOENT on the CALL's object, a method that does not read) leaks its stack; `resume_coroutine()` holds a reference across the resume, the op's `coro_handles` are cleared (they point into the freed stack), sync reads stay inside the coroutine and `stop_coroutine()` is split out of `on_change()`. Carried whole. Tested by the VM tests `ec-optimized` (interval changes under CLS calls) and `ec-coroutine-leak` (heap growth per CALL), both Umbrella |
| 0032 | yes, upstream backport | Umbrella only: #71983 (merged on `umbrella` after 21.2.0); the Objecter's split ops are new in 21.x. Applies unchanged |
| 0033 | yes, upstream backport | Umbrella only: #73231 (merged on `umbrella` after 21.2.0) fixes cf54988c504, which 21.2.0 has and 20.2.5 lacks: `ok-to-stop` and cephadm's upgrade batches could stop OSDs that hold PGs below min_size. Applies unchanged |
| 0034 | yes, upstream backport, variant | #71594 (merged on `umbrella` after 21.2.0, four commits in order); Tentacle carries the same fix from its own backport #71593 (`patches/tentacle/`), since the Umbrella file does not apply to 20.2.5. Applies unchanged |
| 0035 | yes, upstream backport, variant | Umbrella only: not present in 20.2.5. #72063 (Umbrella backport of main's ef640b202c69, merged on `umbrella` after 21.2.0; commit 382765ee2c5, tracker 77242) fixes d3f3bcbcf42, which made the TLS fields dependencies of mgmt-gateway and oauth2-proxy in 21.2.0: `generate_config()` stored the deps without the spec, so the serve loop reconfigured mgmt-gateway every cycle and an upgrade pass that reaches it never completed. 20.2.5's `get_dependencies()` has no TLS deps. Code hunks unchanged; the test's import hunk is ported (0007 and 0022 already add `import pytest` and a cephadmservice import). Applies after 0006-0008 and 0022 |
| 0037 | yes, upstream backport, variant | #71866 (Umbrella backport of main's 1966b0c917, merged on `umbrella` after 21.2.0; commit 597e38b482f; tracker 76565), the same fix as Tentacle's port of #69043. Applies unchanged (offsets only); 21.2.0 already replaces the carried-over ports in `prepare_create()` and has `tests/services/test_mgr.py`, which the commit adapts. Applies after 0035 and before 0013-0017 |
| 0038 | yes, upstream backport | Umbrella only: #75371 (open Umbrella backport of main's 4eeb787ba87, #74182, merged to main 2026-11-24 after 21.2.0; tracker 83440) fixes f1ffb15b74e (ISA-L 2.32.0, in 21.2.0), which dropped `crc32_iscsi_00` and the short-buffer fallback of `ceph_crc32c_intel_fast()`, the dispatch's choice on x86 with SSE 4.2 but no PCLMULQDQ: its length underflows on short buffers ending past an 8-byte boundary and the mon, mgr, CLI and clients segfault at their first messenger frames (a Proxmox VE guest on qemu's default CPU model plus SSE 4.2/AVX2). Such CPUs now get the table-driven code. Open, but it stops a production upgrade. 20.2.5 still has `crc32_iscsi_00` and the fallback. Applies unchanged; tested by the VM test `crc32c-no-pclmul` (both tracks) and `tests/crc32c.py` under `cpu.sh`'s Nehalem model |
| 0040 | yes, upstream backport | Umbrella only: #73338 (Umbrella backport of main's #72727, merged on `umbrella` 2026-11-09 after 21.2.0, commits 134d23fea6e and 42d665357a9; tracker 81794). 21.2.0's `MgrMapCache<PyObject*>::erase()`/`insert()` release entries with `Py_AddPendingCall()`, which never runs in ceph-mgr, so every entry that a pg or osd map change invalidates leaks; the prometheus module's collection thread reads `pg_dump` etc. every `scrape_interval`, growing the active mgr by ~35 MB per collection with 2276 PGs (~140 MB/min). `mgr_map_cache_enabled false` stops it. 20.2.5 has the old TTL cache (default off). Applies unchanged; main's follow-up #73426 (make map cache ownership explicit) is cleanup and not carried. Tested by the VM test `mgr-mapcache-leak` (both tracks; the mgr's RSS slope under prometheus collection) |
| 0041 | yes, upstream backport | Umbrella only: main's ec7f78322 (tracker 83603, PR 74343), which needs a257b9ee4 (PR 72505, tracker 80536; the CEPH block's `nodeid` is the daemon id), neither in a 21.2.x release. 21.2.0 writes `CEPH { register_service = true; nodeid = <rank> }`, so Ganesha 9.x registers as `nfs-ganesha`/`nfs.<rank>`, which cephadm's stray check never matches to the daemon `nfs.<cluster>.<rank>.<gen>.<host>.<suffix>`: CEPHADM_STRAY_DAEMON for every NFS daemon after each mgr start (upstream's v21.2.0 image too). Now the block's `nodeid` is the daemon id and the stray check takes the registered name as is; the grace-table nodeid is unchanged. Tentacle's template has no CEPH block. Applies to 21.2.0 with offsets; `test_ingress.py`'s expected config follows. Tests: upstream's two stray cases in `tests/test_cephadm.py`, and `tests/cephadm.sh` (`stray_check_now`, strict) |
| 0042 | yes | the same file on both tracks (the import line of `area-chart.component.ts` differs, outside the hunks); the minified bundles of 20.2.5 and 21.2.0 have the same code to edit (Carbon Charts 1.27.18 in both) |
| 0043 | yes, upstream backport | Umbrella only: #71277 (open, approved; Umbrella backport of main's #69831, commit b66b6a1e301; trackers 77797 and 79055). Since a8b12bbc8c9 (21.0.0) `MDCache::trim_lru()` counts the throttle with `l_mdss_cache_trim_throttle`, an index of the `mds_server` enum, on the `mds_cache` logger, so `PerfCounters::inc` asserts (`idx > m_lower_bound`) and the MDS aborts whenever one trim reaches `mds_cache_trim_threshold` dentries (a takeover with a big cache, `cache drop`, a lowered cache limit). The counter moves to `mds_cache` (same name; `mds_server.cache_trim_throttle` is gone). 20.2.5 has no such counter. Applies unchanged. Test: the VM test `mds-trim-throttle-umbrella` (threshold 64, 3000 files, `cache drop`: aborts unpatched, patched the MDS stays up and the counter is above 0). Drop when a 21.2.x release has #71277 |

The other fixes on upstream's `umbrella` branch after 21.2.0 (216 commits, reviewed 2026-12-16; 0035 was missed there and
added on 2026-12-18 after a test upgrade with mgmt-gateway hit its loop; 0037, #71866, merged 2026-10-29, was added the same
day for a host-side firewalld shim) are not carried: they
touch paths we do not use or that 21.2.0 does not reach for us (RGW, NVMe-oF, dashboard, the read balancer's
upmap-read mode, the EC omap journal that CephFS data does not use, MDS rejoin with a missing dirfrag, the mon `osd
new` ack race whose cause 53ea121 is not in 21.2.0), or they only clean up. A 21.2.1 release brings them.

Rules:

- A patch is generated from the upstream commits (`git format-patch`, applied to a `v<version>` checkout), its header
  names the PR, commits, trackers, why we carry it, conflicts and when to drop it. Prefer a merged Tentacle backport;
  an open one only for a fix that matters in production, noted in the header.
- Each patch must apply to the exact tarball the track builds (`patch -p1`, no fuzz, no rejects).
- Tests: the upstream unit tests are part of the patches where upstream has them (0004 brings none; 0005's is a
  teuthology test, not run here). CI builds with `WITH_TESTS=false`, so `unittest_scrubber_run` is not built or run.
  The `cephadm-pytest` job (ceph-nix #42) runs the cephadm and mgr cephadm unit tests on the patched source: the tests
  of 0002, 0003, 0006-0011, 0015-0017, 0022-0024, 0030, 0039 (`tests/test_prometheus_engine_restart.py`), 0035 and 0037 (`tests/test_mgr_ports.py` on Tentacle, `tests/services/test_mgr.py` on Umbrella), the existing suite over 0004's code, `tests/test_crash.py` for 0010 and
  0014's two new test files (`orchestrator/tests`, `cephadm/tests`). 0012's C++ test and 0013 (no unit test; checked by
  the ceph-host VM test) are not run by it. The functional tests (`tests/cephadm.sh`, VM tests) deploy with the patched
  cephadm and run OSDs with the patched code.
- Header: every numbered patch starts with a `#` header that names its upstream (`Upstream:`) or says `Own patch`, why
  it is carried (`Why:`), how it is tested or why not (`Test:`), and `Drop when:`. The `patch-tracking` check (ADR 0018)
  fails on a missing upstream, test or drop condition and warns on a missing `Why:` (four older headers have none;
  adding it changes the patch file and so the Ceph build, so it waits for the next change to those patches).
- Tracking (ADR 0018): the release body lists the patches applied to the track and what changed since the previous
  release; the `patch-tracking` flake check keeps the files, the applied lists (read from the Nix evaluation) and this
  ADR's tables in step; `scripts/upstream_refs.py` (workflow `upstream-refs`) re-checks the upstream PRs named in the
  headers. Run it with every `cephSource` bump (and monthly, the workflow is scheduled): a merged PR or a release that
  contains a fix is a patch to drop, an open PR whose commits changed is a patch to regenerate.
- Dropping: when a Ceph bump (`cephSource`) brings a 20.2.x release that contains a fix, remove its patch in the same
  change; a patch that no longer applies fails the build, which is the reminder.
- Release identity: patches change the `ceph-src` store path, so the next release is a new `v20.2.5-<n>` and
  Umbrella's a new `v21.2.0-<n>` (ADR 0013).
- Umbrella carries the patches marked in the table above (`umbrellaBackports` in `default.nix`, each track's list
  explicit). Where 21.2.0 moved the tests or its code differs, the patch has a variant in `patches/umbrella/`, applied
  instead of the file in `patches/tentacle/`; the fix is the same. Checked against the 21.2.0 sources: each patch
  applies with `patch -p1`, no fuzz, in list order. The blkdev patch of ADR 0014 is applied by `common.nix` to both tracks and is
  not in these lists; 0005, 0009, 0010, 0012, 0013-0017, 0019-0021, 0030, 0039 and 0042 are the same file on both tracks
  (`patches/common/`).

The PG-merge race fix (ADR 0020), list `mergeRaceFixes`, applied last on both tracks; one fix, carried and dropped
together. Tested by the VM test `nix/tests/pg-merge-race.nix` (`test-pg-merge-race` and `test-pg-merge-race-umbrella`, in vm-tests):
unpatched runs 49319892547 and 49353275794 (the final test; `expect = "race"`, main's Ceph: 3 of 3 pools stuck premerge+remapped, a frozen pool's pins stripped at once, then `pg_num_actual` every mgr tick (16 in 30 s, run 49440292702; the 24 first recorded also counted entries from before the window, a test bug fixed with case 3's time window), a manual `pg_num_actual` stuck premerge), patched runs 49353296823 and 49373370050 (the final test; case 1 never premerge, the mgr waited 58 times, pg_num at 12 55 s after `nobackfill`; case 2 37 s quiet vs 36 s under 1.75 epochs/s of churn and writes, no back-off; case 3 pins kept, no dispatch; cases 4 and 4b backed off, 4b across osd.2/osd.0; case 5 20 back-offs, 19 and 20 ready reports suppressed by the latch, no OSD assert). Control: 0029 without its bookkeeping hunks backs off once and never again in case 4b (run 49353425183).

| Patch | Upstream | Why |
| --- | --- | --- |
| `0027-mgr-skip-nopgchange-pools-in-adjust-pgs` | ceph/ceph#69112 commit 5c6e53d3bfda (main, merged 2026-11), only its `DaemonServer.cc` hunk, unchanged; no release or backport has it | the mgr resent `pg_num_actual` (EPERM) and stripped the next pair's upmaps on frozen pools (about 1.5 audit entries/s for pools 35/47/59); now `nopgchange` keeps the mgr off the pool. Test: case 3. Drop when a release of the track has 5c6e53d3bf |
| `0028-mgr-merge-only-on-stats-of-the-current-mapping` | own; tracker 44684 (PR #34067 fixed only the single-upmap case); not filed (owner decision) | the mgr stripped identical upmaps from both PGs of the next pair and merged on the stale stats one tick later: premerge+peered for the whole backfill (production 2026-11-25, 3+ h). Now both PGs' stats must match the map's up, acting and primaries. Test: cases 1 and 2. Drop when upstream has an equivalent in a release |
| `0029-osd-back-off-premerge-that-waits-for-backfill` | own; tracker 44684; not filed (owner decision) | the window 0028 leaves (a mapping change between the mgr's send and the mon's commit, a manual `pg_num_actual`, an unpatched mgr): a premerge PG with backfill targets now reports not ready, with a per-interval latch and a fix of the "sent" bookkeeping across two primaries. Test: cases 4, 4b, 5 and 2. Drop when upstream has an equivalent in a release |

| Patch | Umbrella | Why |
|---|---|---|
| 0027, 0028, 0029 | yes | `adjust_pgs`, the premerge code of `PeeringState` and `OSDService`'s merge bookkeeping are the same in 21.2.0 (offsets only; `assert` vs `ceph_assert` lines are outside the hunks), so the same files apply with no fuzz. The VM test runs on both tracks (`test-pg-merge-race-umbrella`) |

The PG-split race fix, list `splitRaceFixes`, applied last on both tracks. It carries the test hook
`osd_debug_shard_map_advance_delay` (dev, default 0), which only `test-pg-split-race` sets; not a feature switch.
A/B with that test (delay 1 s, 12 split cycles, same sequence): the hook alone (Umbrella) asserted in 8 and 7 of 12
cycles (runs 50296777115, 50328710742; the level-20 dump of the latter shows the parent created from an e45 notify
15 ms into the e46 window); with the fix, 0 asserts on both tracks (runs 50316840290, 50328627040), and with 4 merge
cycles added no assert or liveness failure, about 180 merge-pool PG creates in the window per track (run 50367489765).

| Patch | Upstream | Why |
| --- | --- | --- |
| `0036-osd-prime-split-children-of-pgs-created-during-a-map-change` | own; same assert as tracker 56770 (open, another path); not filed (owner decision) | a PG created by peering between `OSD::consume_map()`'s priming of split children and its shard map advance missed the priming, and its split aborted the OSD (`register_and_wake_split_child`). The create site now primes the children up to the published map. Test: `test-pg-split-race`. Drop when upstream fixes the race in a release of the track |

| Patch | Umbrella | Why |
|---|---|---|
| 0036 | yes | the same code in 21.2.0; the same file applies with no fuzz; the VM test runs on both tracks |

## Consequences

- The Tentacle image differs from upstream's 20.2.5 in these fixes only; Umbrella differs from 21.2.0 in the marked ones. ADR 0002 lists them as accepted deviations.
- A new patch is a Ceph rebuild (about 2 h per track on a cold cache), as any source change.
- Running `unittest_scrubber_run` would need a `WITH_TESTS=true` build (a second Ceph build); not done.
