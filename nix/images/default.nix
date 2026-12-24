# Image packages, merged into the flake's packages: one set per Ceph track (`-tentacle`, `-umbrella`).
# `ceph-image` is the Umbrella image. Both tracks' Ceph are from-source builds (about 2 h each on a hosted runner)
# that CI builds once per derivation and caches (ADR 0011); no flake check depends on them.
{ pkgs, self }:
let
  inherit (pkgs) lib;
  mkCephImage = import ./ceph.nix { inherit pkgs; };
  rev = self.rev or self.dirtyRev or "dirty";

  # Everything that depends on the Ceph build, for one track. Companion versions are pinned to what upstream's image
  # of that release ships (ADR 0008); ganeshaVersion is the one that differs between tracks.
  mkTrack =
    {
      ceph,
      cephRef,
      ganeshaVersion,
      smbCtl ? false, # python3-ceph-smb-ctl (gRPC reflection) is a 21.x package
    }:
    let
      python = ceph.pythonEnv.python;
      cephadm = pkgs.callPackage ../pkgs/cephadm.nix { inherit ceph; };
      # CLI tools for hosts (ceph, rados, rbd, osdmaptool, crushtool, mount.ceph): the same Ceph build, a small closure
      ceph-client = pkgs.callPackage ../pkgs/ceph-client.nix { inherit ceph; };
      # not in the image: CI runs it from outside, bind-mounted (tests/cpu.sh)
      smoke = pkgs.callPackage ../pkgs/ceph-smoke.nix { inherit ceph; };
      nfs-ganesha = import ../pkgs/nfs-ganesha.nix {
        inherit pkgs ceph;
        version = ganeshaVersion;
      };

      # iSCSI gateway and libstoragemgmt: neither is in nixpkgs, upstream's image has both
      ledmon = pkgs.callPackage ../pkgs/ledmon.nix { };
      libstoragemgmt = pkgs.callPackage ../pkgs/libstoragemgmt.nix {
        python3 = python;
        inherit ledmon;
      };
      tcmu-runner = pkgs.callPackage ../pkgs/tcmu-runner.nix { inherit ceph; };
      ceph-iscsi = python.pkgs.callPackage ../pkgs/ceph-iscsi.nix { };
    in
    {
      inherit
        cephadm
        ceph-client
        smoke
        ledmon
        libstoragemgmt
        tcmu-runner
        ceph-iscsi
        nfs-ganesha
        ;
      image = mkCephImage {
        inherit
          ceph
          cephadm
          libstoragemgmt
          rev
          cephRef
          ;
        ganesha = nfs-ganesha;
        tcmuRunner = tcmu-runner;
        version = ceph.version;
        extraPackages = [ ceph-iscsi ];
        # the cephadm orchestrator needs asyncssh; nixpkgs' mgr env lacks it
        extraPython =
          with python.pkgs;
          [
            asyncssh
            python3-saml # dashboard SAML SSO; upstream's el9/el10 image has it
            ceph-iscsi
            # dashboard NVMe-oF client (mgr-dashboard Requires in ceph.spec.in); without them its imports fail silently
            grpcio
            grpcio-tools
          ]
          ++ lib.optional smbCtl python.pkgs.grpcio-reflection;
      };
    };

  # the attributes of a track under its suffix
  named = suffix: t: {
    "cephadm-${suffix}" = t.cephadm;
    "ceph-client-${suffix}" = t.ceph-client;
    "ceph-smoke-${suffix}" = t.smoke;
    "ledmon-${suffix}" = t.ledmon;
    "libstoragemgmt-${suffix}" = t.libstoragemgmt;
    "tcmu-runner-${suffix}" = t.tcmu-runner;
    "ceph-iscsi-${suffix}" = t.ceph-iscsi;
    "nfs-ganesha-${suffix}" = t.nfs-ganesha;
    "ceph-image-${suffix}" = t.image;
  };

  # nixpkgs' Ceph scope with our overrides (nix/pkgs/ceph): not in any cache.
  cephs = pkgs.callPackage ../pkgs/ceph { };
  ceph-tentacle = cephs.tentacle;
  ceph-umbrella = cephs.umbrella;

  tentacle = mkTrack {
    ceph = ceph-tentacle;
    cephRef = "tentacle";
    ganeshaVersion = "5.9";
  };

  umbrella = mkTrack {
    ceph = ceph-umbrella;
    cephRef = "umbrella"; # upstream's CEPH_REF for 21.x
    ganeshaVersion = "9.16";
    smbCtl = true;
  };
in
named "tentacle" tentacle
// named "umbrella" umbrella
// {
  inherit ceph-tentacle ceph-umbrella;
  # Ceph plus the test hook of pg-split-race, for that VM test only; never in an image or a release (ADR 0022)
  ceph-tentacle-split-hook = cephs.tentacle-split-hook;
  ceph-umbrella-split-hook = cephs.umbrella-split-hook;
  ceph-image = umbrella.image;
}
