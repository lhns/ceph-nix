# MDCache::trim_lru() on a throttled trim (tracker 77797, ceph/ceph#69831, patch 0043), Umbrella only (20.2 has no such
# counter). 21.2.0 counts the throttle on its own mds_cache logger with an index of the mds_server enum, so
# PerfCounters::inc asserts and the MDS aborts as soon as one trim reaches mds_cache_trim_threshold. One server VM (mon,
# one memstore OSD, one MDS, no cephx, no mgr) and one kernel client VM. Fails if the MDS dies, leaves a crash dump, or
# the throttle path never ran (no vacuous pass).
{
  pkgs,
  self,
  # the Ceph package under test; default: the Umbrella package of this flake
  ceph ? self.packages.x86_64-linux.ceph-umbrella,
}:
let
  inherit (pkgs) lib;
  ips = {
    server = "192.168.1.10";
    client = "192.168.1.11";
  };
  params = {
    inherit ips;
    fsid = "066ae264-2a5d-4729-8001-6ad265f50b03";
    osdUuid = "55ba2294-3e24-478f-bee0-9dca4c231dd9";
  };
  net = ip: {
    networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
      {
        address = ip;
        prefixLength = 24;
      }
    ];
    networking.firewall.enable = false;
    system.stateVersion = "26.05";
  };
in
pkgs.testers.runNixOSTest {
  name = "mds-trim-throttle-umbrella";
  skipTypeCheck = true;
  globalTimeout = 3600;
  nodes.server = {
    imports = [ (net ips.server) ];
    environment.systemPackages = [ ceph ];
    virtualisation = {
      cores = 2;
      memorySize = 3072;
      diskSize = 8192;
    };
    environment.etc."ceph/ceph.conf".text = ''
      [global]
      fsid = ${params.fsid}
      mon_host = ${ips.server}
      auth_cluster_required = none
      auth_service_required = none
      auth_client_required = none
      osd_pool_default_size = 1
      osd_pool_default_min_size = 1
      mon_allow_pool_size_one = true
      mon_warn_on_pool_no_redundancy = false
      osd_crush_chooseleaf_type = 0
      log_file = /var/log/ceph/$cluster-$name.log

      # in memory: no disk flush stalls
      [osd]
      osd_objectstore = memstore
      memstore_device_bytes = 1073741824

      # a trim of more than 64 dentries is throttled; production's default is 262144
      [mds]
      mds_cache_trim_threshold = 64
      mds_cache_memory_limit = 134217728
    '';
  };
  nodes.client = {
    imports = [ (net ips.client) ];
    virtualisation.memorySize = 1536;
  };
  testScript = ''
    import json
    P = json.loads(${builtins.toJSON (builtins.toJSON params)})
  ''
  + builtins.readFile ./mds-trim-throttle/driver.py;
}
