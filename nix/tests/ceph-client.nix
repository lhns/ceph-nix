# VM test of the host's Ceph command line tools (nixosModules.ceph-host, `client.enable`): they run, they come from the
# image's Ceph build, and `mount.ceph` is where the mount helper lookup of `fileSystems` finds it. No cluster: only what
# works without one. Cheap once Ceph is built (CI gets it from the ceph-build action, ADR 0011).
{
  pkgs,
  self,
  # tentacle or umbrella
  track ? "tentacle",
}:
let
  inherit (pkgs) lib;
  packages = self.packages.x86_64-linux;
  cephPkg = packages."ceph-${track}";
  client = packages."ceph-client-${track}";
in
pkgs.testers.runNixOSTest {
  name = "ceph-client${lib.optionalString (track != "tentacle") "-${track}"}";
  skipTypeCheck = true;
  nodes.machine = {
    imports = [ self.nixosModules.ceph-host ];
    services.ceph-host = {
      enable = true;
      image = "localhost/ceph-nix:${cephPkg.version}";
      cephadmPackage = packages."cephadm-${track}".host;
      client.package = client;
      firewall.clusterSource = "192.168.1.0/24";
    };
    networking.nftables.enable = true; # the module asserts it (the firewall-cmd shim's set)
    system.etc.overlay.enable = lib.mkForce false; # the module asserts it
    system.stateVersion = "26.05";
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # the image's version string (tests/cpu.sh runs `ceph --version` in the image)
    out = machine.succeed("ceph --version")
    print(out)
    assert out.startswith("ceph version ${cephPkg.version} "), out
    for tool in ["rados", "rbd", "osdmaptool", "monmaptool"]:
        out = machine.succeed(f"{tool} --version 2>&1")
        assert "${cephPkg.version}" in out, (tool, out)

    # libraries of the image's build: the same store path, not a second Ceph
    for tool in ["osdmaptool", "rbd"]:
        out = machine.succeed(f"ldd $(command -v {tool})")
        print(out)
        assert "${cephPkg.lib}/lib/" in out, (tool, out)

    # the tools do real work without a cluster
    machine.succeed("osdmaptool --createsimple 3 --clobber /tmp/osdmap")
    machine.succeed("osdmaptool --export-crush /tmp/crush.bin /tmp/osdmap")
    out = machine.succeed("crushtool -d /tmp/crush.bin")
    assert "rule replicated_rule" in out, out
    machine.succeed("crushtool --help 2>&1 | grep -i usage")
    rc, out = machine.execute("osdmaptool --help 2>&1")
    print(f"osdmaptool --help: rc={rc} {out}")
    assert out.strip(), out
    machine.succeed("monmaptool --create --add a 192.0.2.1 --fsid 11111111-2222-3333-4444-555555555555 /tmp/monmap")

    # mount.ceph: on PATH, and where mount(8) looks (system.fsPackages)
    machine.succeed("command -v mount.ceph")
    machine.succeed("test -x /run/current-system/sw/bin/mount.ceph")
    machine.succeed("test -x /run/current-system/sw/sbin/mount.ceph")
    machine.succeed("mount.ceph 2>&1 | grep -i mount.ceph")

    # no keyrings or config from Nix
    machine.succeed("test ! -e /etc/ceph")
  '';
}
