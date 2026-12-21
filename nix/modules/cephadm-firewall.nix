# cephadm opens its ports through a firewall-cmd shim on the NixOS firewall (ADR 0021). Imported by ceph-host.nix.
#   - one set `cephadm-ports` in `inet nixos-fw` and one rule that accepts it from the cluster source;
#   - the `firewall-cmd` shim that edits the set, and cephadm-firewall-refill that rebuilds it from the daemons' unit.meta;
#   - firewalld.service (a oneshot that runs the refill), because cephadm only uses firewall-cmd when that unit is
#     enabled and active.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.ceph-host.firewall;

  rundir = "/run/cephadm-firewall";

  # The ports of cephadm's firewalld services (ADR 0021). They stay Nix policy: a service counts as enabled when
  # every one of its ports is open to all sources in this host's declared firewall.
  fw = config.networking.firewall;
  isOpen =
    p: lib.elem p fw.allowedTCPPorts || lib.any (r: r.from <= p && p <= r.to) fw.allowedTCPPortRanges;
  servicePorts = {
    ceph-mon = [
      {
        from = 3300;
        to = 3300;
      }
      {
        from = 6789;
        to = 6789;
      }
    ];
    ceph = [
      {
        from = 6800;
        to = 7300;
      }
    ];
    nfs = [
      {
        from = 2049;
        to = 2049;
      }
    ];
  };
  services = lib.mapAttrs (
    _: ranges: lib.all (r: lib.all isOpen (lib.range r.from r.to)) ranges
  ) servicePorts;

  script = ./cephadm-firewall.py;
  wrapper =
    name: mode:
    pkgs.writeShellScriptBin name ''
      export CEPHADM_FIREWALL_NFT=${pkgs.nftables}/bin/nft
      export CEPHADM_FIREWALL_LOGGER=${pkgs.util-linux}/bin/logger
      export CEPHADM_FIREWALL_RUNDIR=${rundir}
      export CEPHADM_FIREWALL_SERVICES='${builtins.toJSON services}'
      exec ${pkgs.python3}/bin/python3 ${script} ${mode} "$@"
    '';
  shim = wrapper "firewall-cmd" "shim";
  refill = wrapper "cephadm-firewall-refill" "refill";
in
{
  options.services.ceph-host.firewall.clusterSource = lib.mkOption {
    type = lib.types.str;
    example = "192.0.2.0/24";
    description = ''
      The IPv4 prefix that may connect to the ports cephadm opens (the `cephadm-ports` set): the cluster's own
      network. No default, because it cannot be derived: an interface prefix may be wider than the cluster. Ports that
      clients outside it need (mon 3300 and 6789, 6800-7300, NFS 2049, ...) are declared in `networking.firewall`.
    '';
  };

  config = lib.mkMerge [
    (lib.mkIf config.services.ceph-host.enable {
      assertions = [
        {
          assertion = !config.services.firewalld.enable;
          message = "services.firewalld replaces the NixOS firewall; services.ceph-host gives cephadm a firewall-cmd shim on the NixOS firewall instead (ceph-nix ADR 0021)";
        }
        {
          assertion = !fw.enable || config.networking.nftables.enable;
          message = "services.ceph-host opens cephadm's ports in a set of the NixOS firewall's nftables table: set networking.nftables.enable = true (ceph-nix ADR 0021)";
        }
      ];
    })
    # Without a firewall every port is open, and cephadm finds no firewalld and skips it.
    (lib.mkIf (config.services.ceph-host.enable && fw.enable) {
      # Before the chains. The include is part of the table, so a reload of the firewall (it recreates the table in one
      # transaction) brings the set back with its ports. A glob without a match, or a missing directory, is accepted.
      networking.nftables.tables."nixos-fw".content = lib.mkBefore ''
        set cephadm-ports {
          type inet_service
          include "${rundir}/*.nft"
        }
      '';
      networking.firewall.extraInputRules = "ip saddr ${cfg.clusterSource} tcp dport @cephadm-ports accept";

      environment.systemPackages = [
        shim
        refill
      ];

      # A tmpfiles directory, not RuntimeDirectory: the ports file must outlive a stop of the unit, which the firewall
      # reload would otherwise find missing. The shim creates it too.
      systemd.tmpfiles.rules = [ "d ${rundir} 0755 root root -" ];

      # cephadm's probe: `systemctl is-enabled firewalld.service` rc 0 and `is-active` printing "active".
      systemd.services.firewalld = {
        description = "Port set of cephadm (firewall-cmd shim, ceph-nix ADR 0021)";
        # wantedBy nftables.service too: a stop and start of nftables stops this unit (PartOf) and starts it again
        wantedBy = [
          "multi-user.target"
          "nftables.service"
        ];
        after = [ "nftables.service" ];
        partOf = [ "nftables.service" ];
        before = [ "ceph.target" ];
        # A restart during a switch would leave a moment where is-active is not "active", and a deploy in it would skip
        # its ports silently.
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${refill}/bin/cephadm-firewall-refill";
          ExecReload = "${refill}/bin/cephadm-firewall-refill";
        };
      };
    })
  ];
}
