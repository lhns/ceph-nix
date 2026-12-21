# ADR 0021: the firewall-cmd shim against the real cephadmlib of one Ceph track, on the real NixOS firewall.
# A host of nixosModules.ceph-host with cephadm and the ceph CLI stubbed. The cephadm code is `src/cephadm` of the
# track's patched Ceph source (nixpkgs' ceph-src, an applyPatches of the tarball): a download and a patch, no Ceph build.
{
  pkgs,
  self,
  track,
}:
let
  lib = pkgs.lib;
  cephSrc = self.packages.x86_64-linux."ceph-${track}".src;
  # cephadmlib of Umbrella imports ceph.utils from src/python-common (the zipapp bundles it)
  cephadmSrc = pkgs.runCommand "cephadm-src-${track}" { } ''
    mkdir -p $out
    cp -r ${cephSrc}/src/cephadm ${cephSrc}/src/python-common $out/
  '';
  py = pkgs.python3.withPackages (ps: [
    ps.pyyaml
    ps.jinja2
  ]);
  tryconnect = pkgs.writeScriptBin "tryconnect" ''
    #!${pkgs.python3}/bin/python3
    # tryconnect SRC DST PORT: one connect from SRC, prints ok or fail.
    # tryconnect SRC DST PORT_A PORT_B SECONDS: for SECONDS, connects to both ports at the same moment, again and again.
    # A connect is slow after 0.5 s (a dropped SYN is retransmitted after 1 s) and failed after 3 s. It prints the
    # iterations where one port was slow or failed, and "attempts=N onlyA=K onlyB=L both=M": onlyA counts the iterations
    # where PORT_A was slow or failed and PORT_B was not, which is a gap of PORT_A's rule only.
    import select, socket, struct, sys, time

    def start(src, dst, port):
        s = socket.socket()
        s.setblocking(False)
        # reset on close: no TIME_WAIT, so a loop of thousands of connects does not run out of ports
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        s.bind((src, 0))
        s.connect_ex((dst, port))
        return s

    def finish(socks, timeout=3):
        """{port: seconds or None} for sockets that connected or failed"""
        t0 = time.time()
        done = {}
        while len(done) < len(socks) and time.time() - t0 < timeout:
            left = [s for p, s in socks.items() if p not in done]
            _, w, _ = select.select([], left, [], 0.05)
            for p, s in socks.items():
                if s in w and p not in done:
                    done[p] = (time.time() - t0) if s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0 else None
        for s in socks.values():
            s.close()
        return {p: done.get(p) for p in socks}

    src, dst = sys.argv[1], sys.argv[2]
    if len(sys.argv) == 4:
        ok = finish({0: start(src, dst, int(sys.argv[3]))})[0] is not None
        print("ok" if ok else "fail")
        sys.exit(0 if ok else 1)
    a, b, seconds = int(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5])
    end = time.time() + seconds
    n = only_a = only_b = both = 0
    while time.time() < end:
        n += 1
        r = finish({a: start(src, dst, a), b: start(src, dst, b)})
        bad = {p: r[p] is None or r[p] > 0.5 for p in r}
        if bad[a] or bad[b]:
            print("at %.3f %s" % (time.time(), r))
        only_a += bad[a] and not bad[b]
        only_b += bad[b] and not bad[a]
        both += bad[a] and bad[b]
    print("attempts=%d onlyA=%d onlyB=%d both=%d" % (n, only_a, only_b, both))
  '';

  # accepts and closes: the daemon of the test, fast and silent under a loop of thousands of connects
  listener = pkgs.writeScriptBin "listener" ''
    #!${pkgs.python3}/bin/python3
    import socket, sys
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", int(sys.argv[1])))
    s.listen(1024)
    while True:
        s.accept()[0].close()
  '';

  # what the test host declares open to all sources: the mon and OSD ranges (services ceph-mon and ceph), NFS, and
  # 8080 as an ordinary open port; 9047 is not among them, so only the set can open it
  declaredTCP = [
    22
    2049
    3300
    6789
    8080
  ];

  host =
    { pkgs, ... }:
    let
      stub =
        name:
        pkgs.writeShellScriptBin name ''
          echo "${name} stub" >&2
        '';
    in
    {
      imports = [ self.nixosModules.ceph-host ];
      services.ceph-host = {
        enable = true;
        image = "localhost/ceph-nix:test";
        cephadmPackage = stub "cephadm";
        client.package = stub "ceph";
        firewall.clusterSource = "192.168.1.0/24";
      };
      system.etc.overlay.enable = lib.mkForce false; # the module asserts it
      networking.nftables.enable = true;
      networking.firewall.allowedTCPPorts = declaredTCP;
      networking.firewall.allowedTCPPortRanges = [
        {
          from = 6800;
          to = 7300;
        }
      ];
      virtualisation.memorySize = 1024; # three VMs per test, two tests, next to other checks on a 16 GB runner
      environment.systemPackages = [ listener ];
      system.stateVersion = "26.05";
    };
in
pkgs.testers.runNixOSTest {
  name = "cephadm-firewall-${track}";

  # Node numbers follow the alphabet: machine is 1 (192.168.1.1), nonfs 2, peer 3.
  nodes.machine = host;
  # a host that does not declare 2049: the nfs service is refused there
  nodes.nonfs =
    { lib, ... }:
    {
      imports = [ host ];
      virtualisation.memorySize = lib.mkForce 768;
      networking.firewall.allowedTCPPorts = lib.mkForce (lib.filter (p: p != 2049) declaredTCP);
    };
  # the cluster's other host: 192.168.1.5 is inside services.ceph-host.firewall.clusterSource (192.168.1.0/24),
  # 192.168.2.5 is not
  nodes.peer =
    { pkgs, ... }:
    {
      virtualisation.vlans = [ 1 ];
      virtualisation.memorySize = 512;
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "192.168.1.5";
          prefixLength = 24;
        }
        {
          address = "192.168.2.5";
          prefixLength = 24;
        }
      ];
      environment.systemPackages = [ tryconnect ];
    };

  testScript = ''
    import time

    fsid = "00000000-0000-4000-8000-000000000001"
    inside, outside, server = "192.168.1.5", "192.168.2.5", "192.168.1.1"
    # 9047 (keepalived's monitor port for the mgr) is not declared on the test host: only the set opens it
    port = 9047

    def drive(m, cmd):
        return m.execute(f"${py}/bin/python3 ${./cephadm-firewall/driver.py} ${cephadmSrc}/cephadm ${cephadmSrc}/python-common {cmd} 2>&1")

    def live(m):
        out = m.succeed("nft -j list set inet nixos-fw cephadm-ports")
        import json
        elems = [e for i in json.loads(out)["nftables"] for e in i.get("set", {}).get("elem", [])]
        return sorted(elems)

    def meta(m, daemon, ports):
        m.succeed(f"mkdir -p /var/lib/ceph/{fsid}/{daemon}")
        m.succeed(f"echo '{{\"service_name\": \"x\", \"ports\": {ports}}}' > /var/lib/ceph/{fsid}/{daemon}/unit.meta")

    def connect(src, p=port):
        return peer.execute(f"tryconnect {src} {server} {p}")[1].strip()

    # at most two VMs at a time: the CI runner has two cores, and three booting at once starved the job
    machine.start()
    peer.start()
    for m in (machine, peer):
        m.wait_for_unit("multi-user.target")
    machine.succeed("ip route add 192.168.2.0/24 dev eth1")  # the way back to the address outside the cluster source
    machine.succeed("ip -br addr show eth1 | grep -F 192.168.1.1/24")

    with subtest("cephadm's probe: the shim is on PATH, firewalld.service is enabled and active"):
        machine.succeed("command -v firewall-cmd cephadm-firewall-refill")
        rc, out = machine.execute("systemctl is-enabled firewalld.service")
        print("is-enabled:", rc, out)
        assert rc == 0, (rc, out)
        assert machine.succeed("systemctl is-active firewalld.service").strip() == "active"
        out = drive(machine, "probe")[1]
        print(out)
        assert "firewalld ready" in out and "available" in out, out
        assert live(machine) == [], live(machine)

    with subtest("open_ports: open for the cluster source only; a duplicated port is one element"):
        machine.succeed(f"systemd-run --unit=listener-{port} listener {port}")
        machine.succeed("systemd-run --unit=listener-8080 listener 8080")  # open to all
        machine.wait_for_open_port(port)
        assert connect(inside) == "fail" and connect(outside) == "fail"
        rc, out = drive(machine, f"open 9928 9928 9928 {port} {port}")
        print(out)
        assert rc == 0, out
        assert live(machine) == [port, 9928], live(machine)
        machine.succeed("grep -Fx 'elements = { %d, 9928 }' /run/cephadm-firewall/ports.nft" % port)
        assert connect(inside) == "ok", "the cluster source is refused"
        assert connect(outside) == "fail", "another source got through"
        assert connect(outside, 8080) == "ok"  # the path works, only the set blocks
        # cephadm's second call finds the ports and adds nothing
        out = drive(machine, f"open {port}")[1]
        assert "Enabling firewalld port" not in out, out
        assert "is enabled in current zone" in out, out
        journal = machine.succeed("journalctl -t cephadm-firewall -o cat")
        assert "set is now [%d, 9928]" % port in journal, journal

    with subtest("the ports survive systemctl reload nftables (connect loop, never slower than an open port)"):
        before = machine.succeed("nft list set inet nixos-fw cephadm-ports")
        gen = machine.succeed("systemctl show -p InvocationID --value firewalld.service").strip()

        workers = range(8)

        def loop(name, seconds):
            for w in workers:
                peer.succeed(f"systemd-run --unit={name}{w} sh -c '${tryconnect}/bin/tryconnect {inside} {server} {port} 8080 {seconds} > /tmp/{name}{w}.out 2>&1'")

        def counts(name):
            total = {"attempts": 0, "onlyA": 0, "onlyB": 0, "both": 0}
            for w in workers:
                peer.wait_until_succeeds(f"grep -q attempts= /tmp/{name}{w}.out", timeout=60)
                out = peer.succeed(f"cat /tmp/{name}{w}.out").strip()
                print(name, w, out)
                for kv in out.splitlines()[-1].split():
                    k, v = kv.split("=")
                    total[k] += int(v)
            print(name, total)
            return total

        # Port 9047 (the set) and 8080 (an ordinary open port) are connected to at the same moment by four workers. A
        # reload of the NixOS firewall drops a new SYN now and then on any port (the kernel hooks the new, still empty
        # chain before it commits the transaction: the connect then takes 1 s, a SYN retransmit), so some slow connects
        # are expected, on both ports alike. A gap of the set's own would hit 9047 alone, in every worker at each reload.
        loop("control", 5)
        control = counts("control")
        loop("loop", 20)
        time.sleep(2)
        for _ in range(8):
            machine.succeed("systemctl reload nftables.service")
            time.sleep(1.5)
        reload = counts("loop")
        assert reload["attempts"] > 800, reload
        # The set's port may be slow alone about as often as the open port is (8 local runs onlyA/onlyB: 9/8 9/7 11/13 11/15 19/11 13/22 17/16 11/10; CI 28/14). A gap of the set's
        # own hits the connects of every worker at each reload (8 workers x 8 reloads: 64 against 25 at most).
        assert control["onlyA"] <= 2 * control["onlyB"] + 10, control  # a runner stall (both slow) shows here too
        assert reload["onlyA"] <= 2 * reload["onlyB"] + 10, reload
        # and the set is part of the ruleset's own transaction: the include sits in the table the reload recreates
        machine.succeed("grep -l 'include \"/run/cephadm-firewall/\\*.nft\"' /nix/store/*-nftables-rules")
        assert machine.succeed("nft list set inet nixos-fw cephadm-ports") == before
        # the reload did not touch the unit (PartOf does not follow reloads)
        assert machine.succeed("systemctl show -p InvocationID --value firewalld.service").strip() == gen
        assert machine.succeed("systemctl is-active firewalld.service").strip() == "active"

    with subtest("refill from unit.meta after a reboot"):
        meta(machine, "mgr.a", [443, 29443])
        meta(machine, "nfs.b", [2049, 9587, 31311])
        meta(machine, "mgr.c", [9928, 9928, 9928, 9928, 9928, 9928])
        machine.succeed(f"mkdir -p /var/lib/ceph/{fsid}/removed/mgr.old_2026-12-01T00:00:00.000000Z")
        machine.succeed(f"echo '{{\"ports\": [8080, 3000]}}' > /var/lib/ceph/{fsid}/removed/mgr.old_2026-12-01T00:00:00.000000Z/unit.meta")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.succeed("ip route add 192.168.2.0/24 dev eth1")
        assert machine.succeed("systemctl is-active firewalld.service").strip() == "active"
        want = [443, 2049, 9587, 9928, 29443, 31311]
        assert live(machine) == want, live(machine)  # the 9047 of before the reboot is gone: it was never recorded
        machine.succeed("grep -Fx 'elements = { 443, 2049, 9587, 9928, 29443, 31311 }' /run/cephadm-firewall/ports.nft")
        # a ruleset reload keeps them, and the unit's reload (repair) rebuilds them
        machine.succeed("systemctl reload nftables.service")
        assert live(machine) == want
        machine.succeed("nft flush set inet nixos-fw cephadm-ports")
        machine.succeed("systemctl reload firewalld.service")
        assert live(machine) == want, live(machine)
        # an unreadable unit.meta closes nothing
        machine.succeed(f"mkdir -p /var/lib/ceph/{fsid}/mgr.bad && echo '{{broken' > /var/lib/ceph/{fsid}/mgr.bad/unit.meta")
        machine.succeed("nft add element inet nixos-fw cephadm-ports { 1234 }")
        machine.succeed("systemctl reload firewalld.service")
        assert live(machine) == sorted(want + [1234]), live(machine)
        assert "skipping" in machine.succeed("journalctl -t cephadm-firewall -o cat")
        machine.succeed(f"rm -r /var/lib/ceph/{fsid}/mgr.bad")
        machine.succeed("systemctl reload firewalld.service")
        assert live(machine) == want, live(machine)

    with subtest("close_ports: the port closes with its daemon, a port another unit.meta lists stays"):
        meta(machine, "mgr.d", [443])
        machine.succeed(f"rm -r /var/lib/ceph/{fsid}/mgr.a")  # cephadm deletes the directory before it closes the ports
        rc, out = drive(machine, "close 443 29443")
        print(out)
        assert rc == 0, out
        assert live(machine) == [443, 2049, 9587, 9928, 31311], live(machine)  # 29443 closed, 443 kept by mgr.d
        assert "keeping port 443" in machine.succeed("journalctl -t cephadm-firewall -o cat")
        machine.succeed(f"rm -r /var/lib/ceph/{fsid}/mgr.d")
        rc, out = drive(machine, "close 443 443")
        assert rc == 0 and live(machine) == [2049, 9587, 9928, 31311], (out, live(machine))
        machine.succeed("grep -Fx 'elements = { 2049, 9587, 9928, 31311 }' /run/cephadm-firewall/ports.nft")
        # a port that was never open
        rc, out = drive(machine, "close 5555")
        assert rc == 0 and "already closed" in out, out

    with subtest("the services of the daemon forms: yes where declared, a warning where not"):
        for kind in ("mon", "mgr", "mds", "osd", "crash", "nfs"):
            rc, out = drive(machine, f"update {kind}")
            print(kind, out)
            assert rc == 0, (kind, out)
        assert "service ceph-mon is enabled in current zone" in drive(machine, "update mon")[1]
        # no 2049 declared: the nfs service only warns, and the port stays closed
        peer.shutdown()
        nonfs.start()
        nonfs.wait_for_unit("multi-user.target")
        assert nonfs.succeed("systemctl is-active firewalld.service").strip() == "active"
        for kind in ("mon", "mgr", "osd"):
            rc, out = drive(nonfs, f"update {kind}")
            assert rc == 0, (kind, out)
        before = live(nonfs)
        rc, out = drive(nonfs, "update nfs")
        print(out)
        assert rc == 0, out  # the deploy goes on: cephadm would raise only after the daemon has started
        assert live(nonfs) == before == [], (before, live(nonfs))
        journal = nonfs.succeed("journalctl -t cephadm-firewall -o cat")
        assert "warning: nfs: ports 2049/tcp are not declared; declare them in networking.firewall.allowedTCPPorts (ceph-nix ADR 0021)" in journal, journal

    with subtest("unknown calls exit non-zero"):
        for argv in (
            "--state",
            "--permanent --add-port 1/udp",
            "--zone=public --add-port 1/tcp",
            "--add-port 1/tcp",
            "--permanent --add-port 70000/tcp",
            "--permanent --add-service ssh",
            "--permanent --list-all",
        ):
            rc, out = machine.execute(f"firewall-cmd {argv}")
            assert rc == 2, (argv, rc, out)
        assert machine.execute("firewall-cmd --reload")[0] == 0
        assert machine.execute("firewall-cmd --permanent --add-service nfs")[0] == 0  # declared there: no warning, no change
        assert machine.execute("firewall-cmd --permanent --query-port 4444/tcp")[0] == 1
        assert live(machine) == [2049, 9587, 9928, 31311], live(machine)
        assert "unsupported:" in machine.succeed("journalctl -t cephadm-firewall -o cat")
  '';
}
