# The PG-merge race (tracker 44684, 2026-11-25) and its fix, patches 0027-0029 (ADR 0020). One VM: a mon, a bare mgr
# and four memstore OSDs, no cephx, pools of size 2. The mgr's balancer and autoscaler are off, so only
# DaemonServer::adjust_pgs() changes pg_num. Cases (driver.py has the details):
#   1 race: the next merge pairs carry identical upmaps; the mgr strips them and, on stale stats, merges a pair that
#     must backfill (`nobackfill` keeps it there). Unpatched: premerge+remapped. Fixed: never.
#   2 no starvation and no back-off under snap churn (about 2 osdmap epochs/s) and writes.
#   3 `nopgchange` is respected: pins and pg_num of a frozen pool stay, no pg_num_actual/rm-pg-upmap-items for it.
#   4 back-off: `pg_num_actual` by hand on a pair that must backfill is backed off by the OSD (0029).
#   4b a second back-off of a pair whose source and target have different primaries is sent too (0029's bookkeeping).
#   5 latch: strip and merge at once, 20 times, without `nobackfill`; no OSD asserts.
# `expect = "fixed"` (CI) asserts the patched behaviour on all cases; `expect = "race"` asserts the unpatched behaviour
# of cases 1, 3 and 4 (run once against a build without the patches, ADR 0015 records the run).
{
  pkgs,
  self,
  # tentacle or umbrella
  track ? "tentacle",
  # the Ceph package under test; default: the track's package of this flake
  ceph ? self.packages.x86_64-linux."ceph-${track}",
  # "fixed" or "race"
  expect ? "fixed",
  # case names to run, or null for all of the mode's cases
  cases ? null,
}:
let
  inherit (pkgs) lib;
  ip = "192.168.1.10";
  params = {
    inherit ip expect cases;
    fsid = "5b1f0c1e-7a4e-4f0a-9a63-3c0e2b1d8a41";
    osds = 4;
  };
in
pkgs.testers.runNixOSTest {
  name = "pg-merge-race${lib.optionalString (track != "tentacle") "-${track}"}${
    lib.optionalString (expect != "fixed") "-${expect}"
  }";
  skipTypeCheck = true;
  globalTimeout = 3 * 3600;
  nodes.server = {
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = ip;
        prefixLength = 24;
      }
    ];
    networking.firewall.enable = false;
    system.stateVersion = "26.05";
    environment.systemPackages = [
      ceph
      pkgs.python3
    ];
    virtualisation = {
      cores = 4;
      memorySize = 6144;
      diskSize = 8192;
    };
    environment.etc."ceph/ceph.conf".text = ''
      [global]
      fsid = ${params.fsid}
      mon_host = ${ip}
      auth_cluster_required = none
      auth_service_required = none
      auth_client_required = none
      osd_pool_default_size = 2
      osd_pool_default_min_size = 1
      osd_pool_default_pg_autoscale_mode = off
      osd_crush_chooseleaf_type = 0
      mon_allow_pool_delete = true
      mon_max_pg_per_osd = 1000
      mon_warn_on_pool_no_redundancy = false
      # case 3 reads the mgr's commands back from the audit channel (`ceph log last`)
      mon_log_max_summary = 1000
      log_file = /var/log/ceph/$cluster-$name.log

      [mgr]
      # the race needs stats that lag the map; a fixed period, not one the mgr tunes itself
      mgr_stats_period_autotune = false
      debug_mgr = 10

      [osd]
      osd_objectstore = memstore
      memstore_device_bytes = 536870912
      osd_recovery_sleep = 0
      # short PG logs: a few writes after a pin put the old copy behind the log tail (driver.py, age_pins)
      osd_min_pg_log_entries = 5
      osd_max_pg_log_entries = 5
      osd_pg_log_trim_min = 1
    '';
  };
  testScript = ''
    import json
    P = json.loads(${builtins.toJSON (builtins.toJSON params)})
  ''
  + builtins.readFile ./pg-merge-race/driver.py;
}
