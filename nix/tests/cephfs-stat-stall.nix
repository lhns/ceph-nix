# The cross-client CephFS stat stall (tracker 82218/83641, ceph/ceph#73192 and #74245, patch 0019): a writer leaves
# dirty pages, another kernel client stats the files, and an unpatched MDS answers only after its next tick flushes the
# journal. One server VM (mon, one memstore OSD, one MDS, no cephx, no mgr) and two client VMs with kernel 6.12, the
# production writer's kernel, and default dirty writeback. Fails when the writer lacks dirty pages or Fb caps before the
# stats (no vacuous pass), or when the worst stat reaches stallThreshold. Unpatched Ceph stalls 5.00 s, with patch 0019
# 0.04 s.
{
  pkgs,
  self,
  # tentacle or umbrella
  track ? "tentacle",
  # the Ceph package under test; default: the track's package of this flake
  ceph ? self.packages.x86_64-linux."ceph-${track}",
  # seconds, or null to measure only
  stallThreshold ? 1.0,
}:
let
  inherit (pkgs) lib;
  ips = {
    server = "192.168.1.10";
    writer = "192.168.1.11";
    reader = "192.168.1.12";
  };
  params = {
    inherit ips stallThreshold;
    fsid = "066ae264-2a5d-4729-8001-6ad265f50b03";
    osdUuid = "55ba2294-3e24-478f-bee0-9dca4c231dd9";
    load = "${./cephfs-stat-stall/load.py}";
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
  client = ip: {
    imports = [ (net ip) ];
    boot.kernelPackages = pkgs.linuxKernel.packages.linux_6_12;
    environment.systemPackages = [ pkgs.python3 ];
    virtualisation.memorySize = 1536;
  };
in
pkgs.testers.runNixOSTest {
  name = "cephfs-stat-stall${lib.optionalString (track != "tentacle") "-${track}"}";
  skipTypeCheck = true;
  globalTimeout = 2 * 3600;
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

      # in memory: the VM disk's flushes stalled a bluestore kv_commit for 5.9 s in the first run
      [osd]
      osd_objectstore = memstore
      memstore_device_bytes = 1073741824
    '';
  };
  nodes.writer = client ips.writer;
  nodes.reader = client ips.reader;
  testScript = ''
    import json
    P = json.loads(${builtins.toJSON (builtins.toJSON params)})
  ''
  + builtins.readFile ./cephfs-stat-stall/driver.py;
}
