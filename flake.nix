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
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ (import ./nix/overlays/python-certifi.nix) ];
      };
    in
    {
      formatter.${system} = pkgs.nixfmt;

      packages.${system} = import ./nix/images { inherit pkgs self; } // {
        # Slow VM test (about 42 to 52 minutes): run by .github/workflows/vm-tests.yml, not part of `checks`.
        test-ceph-host = import ./nix/tests/ceph-host.nix {
          inherit
            pkgs
            self
            nixos-cloudinit
            opencas-nix
            ;
        };
        test-ceph-cpu = import ./nix/tests/ceph-cpu.nix { inherit pkgs self; };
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
        test-ceph-cpu-umbrella = import ./nix/tests/ceph-cpu.nix {
          inherit pkgs self;
          track = "umbrella";
        };
      };

      nixosModules.ceph-host = import ./nix/modules/ceph-host.nix;

      checks.${system} = {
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
                    clientKernelModules = true;
                    orchestratorKeys = [ "ssh-ed25519 AAAA test" ];
                  };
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
        # Python unit tests of cephadm and the mgr cephadm module on each track's patched source (no Ceph build).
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
