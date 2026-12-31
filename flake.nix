{
  description = "Ceph for x86-64-v2 hosts, built with Nix: container image, cephadm host module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.nixos-cloudinit = {
    url = "github:lhns/nixos-cloudinit";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  # Only the ceph-host VM test uses it: OSDs on an Open CAS device (ADR 0012).
  inputs.opencas-nix = {
    url = "github:lhns/opencas-nix";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      nixos-cloudinit,
      opencas-nix,
    }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      # The source patches a track applies, in apply order, as the evaluation has them (ADR 0018): the paths of
      # `ceph-src.patches` that are files of this repository. nixpkgs' own patches are not in the list.
      appliedPatches = ceph: map toString (builtins.filter builtins.isPath ceph.src.patches);

      # The _finish_splits abort and its fix 0036, with the hook's delay on the OSD that comes in. The hook is not in the
      # production Ceph: the test runs on the track's `-split-hook` package (ADR 0022). An abort dumps the in-memory log
      # (the delayed OSD's at 20); 0036 logs at 1.
      splitRace =
        track: cycles:
        import ./nix/tests/osd-cluster.nix {
          inherit pkgs self track;
          ceph = self.packages.${system}."ceph-${track}-split-hook";
          name = "pg-split-race";
          driver = ./nix/tests/pg-split-race/driver.py;
          osds = 5;
          params = {
            inherit cycles;
            merge_cycles = 4;
            delay = 1.0;
          };
          extraConf = ''
            debug_osd = 1/10
            log_max_recent = 100000
          '';
        };

      # A mon, a mgr and two OSDs on qemu's default CPU model plus the flags of a Proxmox VE guest that lacks PCLMULQDQ
      # (SSE 4.2, AVX2, AES): 21.2.0's crc32c crashed there (patch 0038).
      crc32cNoPclmul =
        track:
        import ./nix/tests/osd-cluster.nix {
          inherit pkgs self track;
          name = "crc32c-no-pclmul";
          driver = ./nix/tests/crc32c-no-pclmul/driver.py;
          files."crc32c.py" = ./tests/crc32c.py;
          osds = 2;
          memorySize = 4096;
          globalTimeout = 3600;
          cpu = "qemu64,-svm,+ssse3,+sse4.1,+sse4.2,+popcnt,+cx16,+movbe,+x2apic,+aes,+xsave,+avx,+f16c,+fma,+abm,+bmi1,+bmi2,+avx2";
        };

      # A mon, a mgr and three OSDs with a 256-PG pool, prometheus collecting every 5 s and writes in flight; the active
      # mgr's RSS must not grow (21.2.0 leaked every erased MgrMapCache entry; upstream #73338, in 21.2.1, was patch 0040).
      mgrMapcacheLeak =
        track:
        import ./nix/tests/osd-cluster.nix {
          inherit pkgs self track;
          name = "mgr-mapcache-leak";
          driver = ./nix/tests/mgr-mapcache-leak/driver.py;
          osds = 3;
          memorySize = 6144;
          globalTimeout = 3600;
        };

      # Messages resent into a new session around a markdown (patch 0061, msgr rebind): CLS loops on an optimized EC pool
      # and a replicated pool while every OSD in turn is marked down, 100 markdowns in all (25 per OSD).
      ecMarkdownDup =
        track:
        import ./nix/tests/osd-cluster.nix {
          inherit pkgs self track;
          name = "ec-markdown-dup";
          driver = ./nix/tests/ec-markdown-dup/driver.py;
          files."workload.py" = ./nix/tests/ec-markdown-dup/workload.py;
          # an OSD is marked down far more often than the default allows within osd_max_markdown_period
          extraConf = "osd_max_markdown_count = 1000";
        };
    in
    {
      formatter.${system} = pkgs.nixfmt;

      packages.${system} = import ./nix/images { inherit pkgs self; } // {
        # JSON {track: [patch path, ...]}: what each track's ceph-src applies, for the release notes and the
        # patch-tracking check (scripts/ceph_patches.py)
        patch-list = pkgs.writeText "ceph-patch-list.json" (
          builtins.toJSON {
            tentacle = appliedPatches self.packages.${system}.ceph-tentacle;
            umbrella = appliedPatches self.packages.${system}.ceph-umbrella;
          }
        );
        # Slow VM test (about 42 to 52 minutes): run by .github/workflows/vm-tests.yml, not part of `checks`.
        test-ceph-host = import ./nix/tests/ceph-host.nix {
          inherit
            pkgs
            self
            nixos-cloudinit
            opencas-nix
            ;
        };
        # A disk moved between two cephadm hosts is activated by `osd activate` (named spec, dm-crypt), CRUSH held until the move.
        test-osd-move = import ./nix/tests/osd-move.nix { inherit pkgs self nixos-cloudinit; };
        test-ceph-cpu = import ./nix/tests/ceph-cpu.nix { inherit pkgs self; };
        # Cross-client stat stall on the MDS tick (job of .github/workflows/vm-tests.yml).
        test-cephfs-stat-stall = import ./nix/tests/cephfs-stat-stall.nix { inherit pkgs self; };
        # The PG-merge race and its fix, patches 0027-0029 (job of .github/workflows/vm-tests.yml; ADR 0020).
        test-pg-merge-race = import ./nix/tests/pg-merge-race.nix { inherit pkgs self; };
        test-pg-merge-race-umbrella = import ./nix/tests/pg-merge-race.nix {
          inherit pkgs self;
          track = "umbrella";
        };
        # An optimized EC pool (allow_ec_optimizations, as our CephFS archive data pool): data, snapshots and their trim,
        # CLS calls under interval changes, deep scrub (jobs of .github/workflows/vm-tests.yml).
        test-ec-optimized = import ./nix/tests/osd-cluster.nix {
          inherit pkgs self;
          name = "ec-optimized";
          driver = ./nix/tests/ec-optimized/driver.py;
          files."workload.py" = ./nix/tests/ec-optimized/workload.py;
        };
        test-ec-optimized-umbrella = import ./nix/tests/osd-cluster.nix {
          inherit pkgs self;
          track = "umbrella";
          name = "ec-optimized";
          driver = ./nix/tests/ec-optimized/driver.py;
          files."workload.py" = ./nix/tests/ec-optimized/workload.py;
        };
        # One client op with a write and an unaligned truncate on an EC pool without allow_ec_optimizations (patch 0044),
        # both tracks; the same cases on a replicated pool are the control (jobs of .github/workflows/vm-tests.yml).
        test-ec-write-truncate = import ./nix/tests/osd-cluster.nix {
          inherit pkgs self;
          name = "ec-write-truncate";
          driver = ./nix/tests/ec-write-truncate/driver.py;
          files."workload.py" = ./nix/tests/ec-write-truncate/workload.py;
        };
        test-ec-write-truncate-umbrella = import ./nix/tests/osd-cluster.nix {
          inherit pkgs self;
          track = "umbrella";
          name = "ec-write-truncate";
          driver = ./nix/tests/ec-write-truncate/driver.py;
          files."workload.py" = ./nix/tests/ec-write-truncate/workload.py;
        };
        # A pool op re-sent by a peon after an election keeps its entity name (patch 0059), both tracks (jobs of
        # .github/workflows/vm-tests.yml).
        test-mon-routed-eperm = import ./nix/tests/mon-routed-eperm.nix { inherit pkgs self; };
        test-mon-routed-eperm-umbrella = import ./nix/tests/mon-routed-eperm.nix {
          inherit pkgs self;
          track = "umbrella";
        };
        # Messages resent into a new session around a markdown (patch 0061), both tracks (jobs of
        # .github/workflows/vm-tests.yml).
        test-ec-markdown-dup = ecMarkdownDup "tentacle";
        test-ec-markdown-dup-umbrella = ecMarkdownDup "umbrella";
        # 6 split cycles in the vm-tests matrix (unfixed, 6-8 of 12 cycles asserted, so a run misses it about 0.4 % of
        # the time); 12 on dispatch (`-long`, e.g. after a change to the OSD's split or map code)
        test-pg-split-race = splitRace "tentacle" 6;
        test-pg-split-race-umbrella = splitRace "umbrella" 6;
        test-pg-split-race-long = splitRace "tentacle" 12;
        test-pg-split-race-long-umbrella = splitRace "umbrella" 12;
        # crc32c on a CPU without PCLMULQDQ (patch 0038), both tracks (jobs of .github/workflows/vm-tests.yml).
        test-crc32c-no-pclmul = crc32cNoPclmul "tentacle";
        test-crc32c-no-pclmul-umbrella = crc32cNoPclmul "umbrella";
        # A throttled MDS cache trim must not abort the MDS (patch 0043), Umbrella only (20.2 has no such counter; job of
        # .github/workflows/vm-tests.yml).
        test-mds-trim-throttle-umbrella = import ./nix/tests/mds-trim-throttle.nix { inherit pkgs self; };
        # CLS calls on an optimized EC pool must not leak coroutine stacks (patch 0031), Umbrella only (20.2 has no
        # coroutine path); the loop also runs on an EC pool without optimizations as the control.
        test-ec-coroutine-leak-umbrella = import ./nix/tests/osd-cluster.nix {
          inherit pkgs self;
          track = "umbrella";
          name = "ec-coroutine-leak";
          driver = ./nix/tests/ec-coroutine-leak/driver.py;
          files."workload.py" = ./nix/tests/ec-coroutine-leak/workload.py;
          globalTimeout = 3600;
        };
        # The active mgr's memory under prometheus collection (upstream #73338, in 21.2.1), both tracks (Tentacle is the control).
        test-mgr-mapcache-leak = mgrMapcacheLeak "tentacle";
        test-mgr-mapcache-leak-umbrella = mgrMapcacheLeak "umbrella";
        # The host's CLI tools (client.enable), per track; needs the Ceph build like the others, but boots one small VM.
        test-ceph-client = import ./nix/tests/ceph-client.nix { inherit pkgs self; };
        test-ceph-client-umbrella = import ./nix/tests/ceph-client.nix {
          inherit pkgs self;
          track = "umbrella";
        };
        # The same tests with the Umbrella image; Ceph comes from the ceph-build action in CI (ADR 0011).
        test-ceph-host-umbrella = import ./nix/tests/ceph-host.nix {
          inherit
            pkgs
            self
            nixos-cloudinit
            opencas-nix
            ;
          track = "umbrella";
        };
        test-osd-move-umbrella = import ./nix/tests/osd-move.nix {
          inherit pkgs self nixos-cloudinit;
          track = "umbrella";
        };
        test-ceph-cpu-umbrella = import ./nix/tests/ceph-cpu.nix {
          inherit pkgs self;
          track = "umbrella";
        };
      };

      nixosModules.ceph-host = import ./nix/modules/ceph-host.nix;

      checks.${system} = {
        # TEMPORARY: hot-plug feasibility spike for the osd-move VM test
        disk-move-spike = import ./nix/tests/disk-move-spike.nix { inherit pkgs; };
        # Evaluates a system using the ceph-host module, without building it.
        ceph-host-eval =
          let
            sys = nixpkgs.lib.nixosSystem {
              inherit system;
              modules = [
                self.nixosModules.ceph-host
                {
                  services.ceph-host = {
                    enable = true;
                    image = "localhost/ceph-nix:test";
                    cephadmPackage = self.packages.${system}.cephadm-tentacle.host;
                    client.package = self.packages.${system}.ceph-client-tentacle;
                    clientKernelModules = true;
                    orchestratorKeys = [ "ssh-ed25519 AAAA test" ];
                    firewall.clusterSource = "192.0.2.0/24";
                  };
                  networking.nftables.enable = true;
                  boot.loader.grub.enable = false;
                  fileSystems."/" = {
                    device = "none";
                    fsType = "tmpfs";
                  };
                  system.stateVersion = "26.05";
                }
              ];
            };
          in
          pkgs.writeText "ceph-host-eval" (
            builtins.unsafeDiscardStringContext sys.config.system.build.toplevel.drvPath
          );
        # Python unit tests of cephadm, ceph-volume and the mgr cephadm module on each track's patched source (no Ceph build).
        cephadm-pytest-tentacle = import ./nix/tests/cephadm-pytest.nix {
          inherit pkgs;
          ceph = self.packages.${system}.ceph-tentacle;
          track = "tentacle";
        };
        cephadm-pytest-umbrella = import ./nix/tests/cephadm-pytest.nix {
          inherit pkgs;
          ceph = self.packages.${system}.ceph-umbrella;
          track = "umbrella";
        };
        # Every patch of a track (nixpkgs', common.nix's and ours) applies to its tarball with `patch --fuzz=0` (ADR 0015).
        # The same applyPatches as the build's `ceph.src` with the flag, so the build's source keeps its store path: a
        # patch that needs fuzz, or a release bump that brings it, fails here and not silently in the build.
        patches-no-fuzz-tentacle = self.packages.${system}.ceph-tentacle.src.overrideAttrs {
          patchFlags = [
            "-p1"
            "--fuzz=0"
          ];
        };
        patches-no-fuzz-umbrella = self.packages.${system}.ceph-umbrella.src.overrideAttrs {
          patchFlags = [
            "-p1"
            "--fuzz=0"
          ];
        };
        # The firewall-cmd shim of the ceph-host module (ADR 0021): unit tests with nft faked, and VM tests that drive
        # each track's real cephadmlib against it on the NixOS firewall (a download of the Ceph source, no Ceph build).
        cephadm-firewall-shim =
          pkgs.runCommand "cephadm-firewall-shim" { nativeBuildInputs = [ pkgs.python3 ]; }
            ''
              cd ${self}
              python3 -I -B -m unittest discover -v -s nix/tests/cephadm-firewall
              touch $out
            '';
        cephadm-firewall-tentacle = import ./nix/tests/cephadm-firewall.nix {
          inherit pkgs self;
          track = "tentacle";
        };
        cephadm-firewall-umbrella = import ./nix/tests/cephadm-firewall.nix {
          inherit pkgs self;
          track = "umbrella";
        };
        # The patch files, the applied lists and ADR 0015 agree, and the scripts that check and render them work
        # (ADR 0018). Reads the patch lists from the evaluation; builds no Ceph.
        patch-tracking =
          pkgs.runCommand "patch-tracking"
            {
              nativeBuildInputs = [ pkgs.python3 ];
              PYTHONDONTWRITEBYTECODE = "1";
            }
            ''
              cd ${self}
              python3 -I -m unittest discover -v -s scripts/tests
              python3 -I scripts/ceph_patches.py check --root ${self} --lists ${
                self.packages.${system}.patch-list
              }
              touch $out
            '';
        formatting =
          pkgs.runCommand "formatting"
            {
              nativeBuildInputs = [
                pkgs.nixfmt
                pkgs.findutils
              ];
            }
            ''
              cd ${self}
              find . -name '*.nix' -exec nixfmt --check {} +
              touch $out
            '';
      };
    };
}
