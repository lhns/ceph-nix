# A NixOS host for Ceph daemons run by cephadm (ADR 0004).
#
# cephadm expects an FHS host: it writes units to /etc/systemd/system (a store symlink on NixOS),
# and its units and the orchestrator's helper scripts call /bin/bash, /usr/bin/python3, LVM tools in
# /usr/sbin and so on. This module provides those pieces; it does not import nixos-cloudinit or choose
# a bootloader, networking or disks. cephadm opens its daemons' ports through a firewall-cmd shim on the NixOS
# firewall (cephadm-firewall.nix, ADR 0021).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.ceph-host;
  ports = import ./cephadm-ports.nix { inherit lib; };

  stateDir = "/var/lib/ceph-nix";
  unitsState = "${stateDir}/systemd-units";
  upper = "${unitsState}/upper";
  corePath = lib.makeBinPath [
    pkgs.coreutils
    pkgs.util-linux
  ];

  keepPath = lib.makeBinPath [
    pkgs.coreutils
    pkgs.gnugrep
    pkgs.util-linux
  ];

  # LVM tools ceph-volume runs on the host through nsenter; it only searches /usr/sbin and friends.
  lvmTools = [
    "dmsetup"
    "lvchange"
    "lvcreate"
    "lvdisplay"
    "lvextend"
    "lvm"
    "lvreduce"
    "lvremove"
    "lvrename"
    "lvresize"
    "lvs"
    "pvchange"
    "pvcreate"
    "pvdisplay"
    "pvmove"
    "pvremove"
    "pvresize"
    "pvs"
    "vgchange"
    "vgcreate"
    "vgdisplay"
    "vgextend"
    "vgreduce"
    "vgremove"
    "vgrename"
    "vgs"
  ];
  usrSbin =
    pkgs.runCommand "ceph-host-usr-sbin"
      {
        lvm = lib.getBin pkgs.lvm2;
      }
      ''
        mkdir -p $out
        for t in ${toString lvmTools}; do
          ln -s $lvm/bin/$t $out/$t
        done
      '';

  # switch-to-configuration stops active units whose file is in /etc/systemd/system but not in the new
  # generation, which takes every daemon down through PartOf. X-StopOnRemoval=false prevents that. Our
  # cephadm (host and image) writes it itself, so a unit that has it needs nothing. Backstop for a unit that lacks it,
  # i.e. one written by an unpatched cephadm (e.g. an upstream image during a migration, or a regression in ours):
  # it gets a drop-in, from activation and whenever cephadm changes the unit directory, and a warning in the journal,
  # so the backstop does not hide the cause.
  keepUnits = pkgs.writeShellScript "ceph-host-keep-units" ''
    PATH=${keepPath}
    for f in ${upper}/ceph*.service ${upper}/ceph*.target; do
      [ -f "$f" ] || continue
      grep -qx 'X-StopOnRemoval=false' "$f" && continue
      n=$(basename "$f")
      d=/etc/systemd/system/$n.d
      [ -e "$d/90-nixos-keep.conf" ] && continue
      mkdir -p "$d"
      printf '[Unit]\nX-StopOnRemoval=false\n' > "$d/90-nixos-keep.conf"
      logger -t ceph-host-keep-units -p daemon.warning \
        "$n lacks X-StopOnRemoval=false (written by an unpatched cephadm); wrote $d/90-nixos-keep.conf"
    done
  '';
in
{
  imports = [
    ./cephadm-firewall.nix
    (lib.mkRemovedOptionModule [ "services" "ceph-host" "stateDir" ] ''
      The state (the unit directory overlay) is fixed at /var/lib/ceph-nix: nothing needed another place, and a moved
      directory would orphan the units cephadm wrote there.
    '')
    (lib.mkRemovedOptionModule [ "services" "ceph-host" "openFirewall" ] ''
      cephadm now opens its daemons' ports itself, through a firewall-cmd shim, to
      services.ceph-host.firewall.clusterSource only (ceph-nix ADR 0021). Declare in networking.firewall what clients
      outside that source need: mon ${ports.show "ceph-mon"}, the ${ports.show "ceph"} range, NFS ${ports.show "nfs"}. The shim reports the firewalld
      services ceph-mon, ceph and nfs as enabled only when the host declares their ports, and warns in the journal
      (tag cephadm-firewall) when cephadm asks for one that is not declared.
    '')
  ];

  options.services.ceph-host = {
    enable = lib.mkEnableOption "a Ceph host managed by cephadm";

    image = lib.mkOption {
      type = lib.types.str;
      example = "ghcr.io/lhns/ceph-nix:v20.2.5-1@sha256:...";
      description = ''
        Container image cephadm uses, exported as `CEPHADM_IMAGE` so `cephadm bootstrap` picks it
        up and written to `/etc/ceph-nix/image`. Pin it by digest, at the Ceph release of
        `cephadmPackage`. No default until our images are released: upstream's needs x86-64-v3.
      '';
    };

    cephadmPackage = lib.mkOption {
      type = lib.types.package;
      example = lib.literalExpression "ceph-nix.packages.x86_64-linux.cephadm-tentacle.host";
      description = ''
        cephadm for this host: the build our image ships, run with the host's python3. Use
        `ceph-nix.packages.x86_64-linux.cephadm-tentacle.host` or `cephadm-umbrella.host`, the track of
        `image`'s release. Required: a default would be built from nixpkgs' Ceph, which is neither track.
        Its units carry `X-StopOnRemoval=false`; the drop-in writer covers units written by an unpatched
        cephadm (an upstream image).
      '';
    };

    orchestratorKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        SSH public keys allowed to log in as root, e.g. the cluster's `/etc/ceph/ceph.pub`
        (cephadm manages other hosts as root over SSH).
      '';
    };

    client = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Put the Ceph command line tools on the host: `ceph`, `rados`, `rbd`, `osdmaptool`, `crushtool`,
          `monmaptool` and `mount.ceph` (also for `fileSystems` of type `ceph`, through `system.fsPackages`). The
          daemons run in containers, so these are the only Ceph binaries on the host. No keyrings and no
          `/etc/ceph` content: bootstrap and the admin keys stay outside Nix.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        example = lib.literalExpression "ceph-nix.packages.x86_64-linux.ceph-client-tentacle";
        description = ''
          The tools, from the same Ceph build as the image. Use
          `ceph-nix.packages.x86_64-linux.ceph-client-tentacle` or `ceph-client-umbrella`, the track of `image`'s
          release. Required (unless `client.enable` is false) for the same reason as `cephadmPackage`: a default would
          be built from nixpkgs' Ceph, which is neither track.
        '';
      };
    };

    clientKernelModules = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Load the `rbd` and `ceph` kernel client modules, for hosts that map RBD images or mount
        CephFS. mon, mgr and OSD hosts do not need them.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(config.system.etc.overlay.enable or false);
        message = ''
          services.ceph-host does not support system.etc.overlay.enable: the writable
          /etc/systemd/system is built on classic /etc (activation replaces the store symlink with an
          overlay mount), and the combination is untested. Set system.etc.overlay.enable = false.
        '';
      }
      {
        assertion =
          !config.boot.initrd.systemd.enable
          || builtins.elem "overlay" (
            config.boot.initrd.availableKernelModules ++ config.boot.initrd.kernelModules
          );
        message = ''
          services.ceph-host needs the overlay module in the initrd: with systemd in stage 1 the
          activation script mounts the unit overlay there. Keep "overlay" in
          boot.initrd.availableKernelModules.
        '';
      }
    ];

    # The initrd autoloads only its own modules, and activation runs there with systemd stage 1.
    # VM tests hide this: qemu-vm's host /nix/store overlay already pulls `overlay` in.
    boot.initrd.availableKernelModules = [ "overlay" ];

    # cephadm needs a root shell over SSH.
    services.openssh.enable = lib.mkDefault true;
    services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
    users.users.root.openssh.authorizedKeys.keys = cfg.orchestratorKeys;

    virtualisation.podman.enable = true;
    services.chrony.enable = true;
    environment.systemPackages = [
      cfg.cephadmPackage
      pkgs.lvm2
      pkgs.python3
    ]
    ++ lib.optional cfg.client.enable cfg.client.package;
    system.fsPackages = lib.optional cfg.client.enable cfg.client.package;
    boot.kernelModules = lib.mkIf cfg.clientKernelModules [
      "rbd"
      "ceph"
    ];

    environment.variables.CEPHADM_IMAGE = cfg.image;

    environment.etc = {
      "ceph-nix/image".text = cfg.image + "\n";
      # cephadm's units read EnvironmentFile=-/etc/environment, and their ExecStop runs `bash` from
      # PATH, which systemd's default PATH on NixOS lacks. Host-wide for every unit that reads it.
      "environment".text = ''
        PATH=/run/wrappers/bin:/run/current-system/sw/bin
      '';
    };

    # The FHS paths cephadm's units, the mgr's copy of cephadm and ceph-volume hard-code.
    systemd.tmpfiles.rules = [
      "L+ /bin/bash - - - - ${pkgs.bash}/bin/bash"
      "L+ /bin/rm - - - - ${pkgs.coreutils}/bin/rm"
      "L+ /bin/ls - - - - ${pkgs.coreutils}/bin/ls"
      "L+ /usr/bin/python3 - - - - ${pkgs.python3}/bin/python3"
      "L+ /usr/sbin - - - - ${usrSbin}"
      # cephadm's iscsi units bind-mount the host's /lib/modules (tcmu-runner and rbd-target-gw load kernel modules)
      "d /lib 0755 root root - -"
      "L+ /lib/modules - - - - /run/booted-system/kernel-modules/lib/modules"
      # every cephadm call writes /etc/logrotate.d/cephadm and fails without the directory
      "d /etc/logrotate.d 0755 root root - -"
      "d ${stateDir} 0755 root root - -"
      "d ${upper} 0755 root root - -"
    ];

    # cephadm writes /etc/logrotate.d/{cephadm,ceph-<fsid>}; NixOS's logrotate does not read that directory.
    services.logrotate = {
      enable = true;
      settings.header.include = "/etc/logrotate.d";
      checkConfig = false; # the build sandbox has no /etc/logrotate.d
    };
    # The postrotate of ceph-<fsid> HUPs the daemons with `killall ... || pkill ... || true`; killall fails
    # when one of the names has no process, so both run. Without them in the unit's PATH the daemons kept
    # writing to the rotated file, and its deletion took their logs with it.
    systemd.services.logrotate.path = [
      pkgs.psmisc
      pkgs.procps
    ];

    # Writable /etc/systemd/system. It is a symlink into the store on NixOS (also with etc.overlay),
    # so cephadm cannot write units there. Every activation drops the overlay before `etc` (so
    # setup-etc can place its symlink), then replaces the symlink with an overlay mount: lower is a
    # copy of this generation's unit directory, upper is persistent and holds what cephadm wrote.
    # Units that cephadm removed stay removed (whiteouts persist across generations).
    system.activationScripts.cephHostUnitDirPre = {
      deps = [ "specialfs" ];
      text = ''
        (
          PATH=${corePath}
          if mountpoint -q /etc/systemd/system; then
            umount /etc/systemd/system || umount -l /etc/systemd/system
          fi
          if [ -d /etc/systemd/system ] && [ ! -L /etc/systemd/system ]; then
            rmdir /etc/systemd/system
          fi
        )
      '';
    };
    system.activationScripts.etc.deps = [ "cephHostUnitDirPre" ];
    system.activationScripts.cephHostUnitDir = {
      deps = [ "etc" ];
      text = ''
        (
          PATH=${corePath}
          # No `set -e`: it is ignored in a subshell on the left of `||`, so check each step.
          mkdir -p ${upper} ${unitsState}/work /run/ceph-nix || exit 1
          lower=$(mktemp -d /run/ceph-nix/units-lower.XXXXXX) || exit 1
          cp -a "$(readlink -f /etc/systemd/system)/." "$lower/" || exit 1
          rm /etc/systemd/system || exit 1
          mkdir /etc/systemd/system || exit 1
          if ! mount -t overlay overlay \
            -o lowerdir="$lower",upperdir=${upper},workdir=${unitsState}/work /etc/systemd/system; then
            # Leave systemd the generation's units, not an empty directory.
            rmdir /etc/systemd/system
            rm -rf "$lower"
            ln -s /etc/static/systemd/system /etc/systemd/system
            echo "ceph-host: cannot mount the unit overlay on /etc/systemd/system" >&2
            exit 1
          fi
          for d in /run/ceph-nix/units-lower.*; do
            [ "$d" = "$lower" ] || rm -rf "$d"
          done
          ${keepUnits}
        ) || _localstatus=$?
      '';
    };

    systemd.paths.ceph-host-keep-units = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = upper;
    };
    systemd.services.ceph-host-keep-units = {
      description = "Keep cephadm's units running across NixOS switches";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = keepUnits;
      };
    };
  };
}
