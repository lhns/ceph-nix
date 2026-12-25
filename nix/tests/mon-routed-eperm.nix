# Monitor::resend_routed_requests() (patch 0059): a peon re-sends the requests it forwarded to a leader that went away,
# and built the MForward without the entity name, so the new leader looked up an empty name in the key server and a
# client with mon caps `profile rbd` got EPERM on an unmanaged-snap pool op. Needs cephx. One VM with three mons on
# one IP (ports 3300-3302), one memstore OSD, no mgr. Two clients on mon c (profile rbd, and `allow *` as control, which
# passes the mon cap check without the lookup) loop snap create/remove while the leader is SIGSTOPped and resumed.
# Fails if the re-send path never ran, the control failed, or the profile-rbd client got any error.
{
  pkgs,
  self,
  # tentacle or umbrella
  track ? "tentacle",
  # the Ceph package under test; default: the track's package of this flake
  ceph ? self.packages.x86_64-linux."ceph-${track}",
  # leader stop/resume cycles
  cycles ? 4,
  globalTimeout ? 1800,
}:
let
  inherit (pkgs) lib;
  ip = "192.168.1.10";
  mons = {
    a = {
      v2 = 3300;
      v1 = 6789;
    };
    b = {
      v2 = 3301;
      v1 = 6790;
    };
    c = {
      v2 = 3302;
      v1 = 6791;
    };
  };
  addrv = m: "[v2:${ip}:${toString mons.${m}.v2},v1:${ip}:${toString mons.${m}.v1}]";
  params = {
    inherit ip cycles track;
    fsid = "5d1c7f0a-93b4-4c1e-8a2f-6e0b7d3c4a19";
    mons = lib.mapAttrs (m: _: addrv m) mons;
  };
in
pkgs.testers.runNixOSTest {
  name = "mon-routed-eperm${lib.optionalString (track != "tentacle") "-${track}"}";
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
      memorySize = 4096;
      diskSize = 6144;
    };
    environment.etc = {
      "mon-routed-eperm/workload.py".source = ./mon-routed-eperm/workload.py;
      "ceph/ceph.conf".text = ''
        [global]
        fsid = ${params.fsid}
        mon_host = ${lib.concatStringsSep "," (map addrv (lib.attrNames mons))}
        auth_cluster_required = cephx
        auth_service_required = cephx
        auth_client_required = cephx
        osd_pool_default_size = 1
        osd_pool_default_min_size = 1
        osd_pool_default_pg_autoscale_mode = off
        osd_crush_chooseleaf_type = 0
        mon_allow_pool_size_one = true
        mon_warn_on_pool_no_redundancy = false
        log_file = /var/log/ceph/$cluster-$name.log

        [mon]
        # the re-send is logged at level 10
        debug_mon = 10

        ${lib.concatStrings (
          lib.mapAttrsToList (m: _: ''
            [mon.${m}]
            public_addrv = ${addrv m}

          '') mons
        )}
        [osd]
        osd_objectstore = memstore
        memstore_device_bytes = 536870912
      '';
    };
  };
  testScript = ''
    import json
    P = json.loads(${builtins.toJSON (builtins.toJSON params)})
  ''
  + builtins.readFile ./mon-routed-eperm/driver.py;
}
