# A one-VM cluster for OSD-path tests: a mon, a bare mgr and file-backed BlueStore OSDs, no cephx, started by
# osd-cluster/cluster.py (bootstrap and helpers, after driver-prelude.py), then the test's own driver. BlueStore rather
# than memstore because completions that run on commit (split finishing, scrub, snap trim) are then asynchronous as on
# a real OSD.
{
  pkgs,
  self,
  # test name (the track is appended when not tentacle)
  name,
  # the test's driver, appended to cluster.py
  driver,
  # tentacle or umbrella
  track ? "tentacle",
  # the Ceph package under test; default: the track's package of this flake
  ceph ? self.packages.x86_64-linux."ceph-${track}",
  osds ? 4,
  # parameters for the driver (`P` in Python)
  params ? { },
  # extra ceph.conf lines, appended after the defaults
  extraConf ? "",
  # files placed under /etc/<name>/ in the VM (Python helpers run there with the rados module, `/run/pyrados`)
  files ? { },
  memorySize ? 8192,
  # a qemu `-cpu` model for the VM (default: the NixOS test driver's)
  cpu ? null,
  globalTimeout ? 3 * 3600,
}:
let
  inherit (pkgs) lib;
  ip = "192.168.1.10";
  allParams = params // {
    inherit ip osds track;
    fsid = "8c6a3e52-41b7-4f0e-9d7c-2a1b0c9e5f13";
  };
in
pkgs.testers.runNixOSTest {
  name = "${name}${lib.optionalString (track != "tentacle") "-${track}"}";
  skipTypeCheck = true;
  inherit globalTimeout;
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
      inherit memorySize;
      diskSize = 16384;
      qemu.options = lib.mkIf (cpu != null) (lib.mkAfter [ "-cpu ${cpu}" ]);
    };
    environment.etc = lib.mapAttrs' (n: f: lib.nameValuePair "${name}/${n}" { source = f; }) files // {
      "ceph/ceph.conf".text = ''
        [global]
        fsid = ${allParams.fsid}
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
        log_file = /var/log/ceph/$cluster-$name.log

        [osd]
        osd_objectstore = bluestore
        bluestore_block_size = 6442450944
        bluestore_block_create = true
        # small, fixed memory: several OSDs share the VM
        osd_memory_target = 939524096
        bluestore_cache_autotune = false
        bluestore_cache_size = 134217728
        osd_recovery_sleep = 0
        osd_scrub_sleep = 0
        ${extraConf}
      '';
    };
  };
  testScript = ''
    import json
    P = json.loads(${builtins.toJSON (builtins.toJSON allParams)})
  ''
  + builtins.readFile ./driver-prelude.py
  + builtins.readFile ./osd-cluster/cluster.py
  + builtins.readFile driver;
}
