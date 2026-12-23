"""Unit tests of the firewall-cmd shim and the refill (nix/modules/cephadm-firewall.py, ADR 0021), with nft faked.

    python3 -m unittest discover -s nix/tests/cephadm-firewall
"""
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import re
import tempfile
import unittest
from unittest import mock


def load_script():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "modules", "cephadm-firewall.py")
    loader = importlib.machinery.SourceFileLoader("cephadm_firewall", path)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


mod = load_script()
SERVICES = {"ceph-mon": True, "ceph": True, "nfs": False}
HINTS = {"nfs": "2049/tcp is not declared; declare it in networking.firewall.allowedTCPPorts"}


class FakeNft:
    """nft's side of the set: the live elements, changed by the transactions of load_script()."""

    def __init__(self, live=()):
        self.live = set(live)
        self.scripts = []
        self.fail = False

    def __call__(self, args, stdin=None):
        if self.fail:
            raise mod.FirewallError("nft failed")
        if args[:3] == ["-j", "list", "set"]:
            return json.dumps(
                {"nftables": [{"metainfo": {}}, {"set": {"name": "cephadm-ports", "elem": sorted(self.live)}}]}
                if self.live
                else {"nftables": [{"metainfo": {}}, {"set": {"name": "cephadm-ports"}}]}
            )
        assert args == ["-f", "-"], args
        self.scripts.append(stdin)
        for line in stdin.splitlines():
            if line.startswith("flush set"):
                self.live = set()
            else:
                m = re.fullmatch(r"add element inet nixos-fw cephadm-ports \{ ([\d, ]+) \}", line)
                assert m, line
                self.live |= {int(p) for p in m.group(1).split(", ")}
        return ""


class Case(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.run_dir = os.path.join(self.tmp.name, "run", "cephadm-firewall")  # does not exist yet
        self.ceph = os.path.join(self.tmp.name, "ceph")
        self.nft = FakeNft()
        self.logs = []
        self.fw = mod.Firewall("nft", self.run_dir, self.ceph, SERVICES, HINTS, self.logs.append)
        p = mock.patch.object(mod.Firewall, "run_nft", lambda s, a, i=None: self.nft(a, i))
        p.start()
        self.addCleanup(p.stop)

    def meta(self, fsid, daemon, contents):
        d = os.path.join(self.ceph, fsid, daemon)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "unit.meta"), "w") as f:
            f.write(contents if isinstance(contents, str) else json.dumps(contents))

    def shim(self, *argv):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            rc = self.fw.shim(list(argv))
        return rc, out.getvalue().strip()

    def file(self):
        with open(os.path.join(self.run_dir, "ports.nft")) as f:
            return f.read()


class ArgvTests(unittest.TestCase):
    def test_supported(self):
        self.assertEqual(mod.parse_argv(["--reload"]), ("reload", None))
        self.assertEqual(mod.parse_argv(["--permanent", "--query-port", "9928/tcp"]), ("query-port", 9928))
        self.assertEqual(mod.parse_argv(["--permanent", "--add-port", "1/tcp"]), ("add-port", 1))
        self.assertEqual(mod.parse_argv(["--permanent", "--remove-port", "65535/tcp"]), ("remove-port", 65535))
        for s in ("ceph-mon", "ceph", "nfs"):
            self.assertEqual(mod.parse_argv(["--permanent", "--query-service", s]), ("query-service", s))
            self.assertEqual(mod.parse_argv(["--permanent", "--add-service", s]), ("add-service", s))

    def test_unsupported(self):
        bad = [
            [],
            ["--state"],
            ["--reload", "--permanent"],
            ["--add-port", "1/tcp"],  # no --permanent
            ["--permanent", "--add-port", "1/udp"],
            ["--permanent", "--add-port", "1"],
            ["--permanent", "--add-port", "0/tcp"],
            ["--permanent", "--add-port", "65536/tcp"],
            ["--permanent", "--add-port", "-1/tcp"],
            ["--permanent", "--add-port", "+1/tcp"],
            ["--permanent", "--add-port", "6800-7300/tcp"],
            ["--permanent", "--add-port", "x/tcp"],
            ["--permanent", "--add-port", "١/tcp"],  # a non-ASCII digit
            ["--permanent", "--add-port", "1/tcp", "--zone=public"],
            ["--zone=public", "--permanent", "--add-port", "1/tcp"],
            ["--zone=public", "--add-port", "1/tcp"],
            ["--permanent", "--zone=public", "--add-port", "1/tcp"],
            ["--permanent", "--query-service", "http"],
            ["--permanent", "--add-service", "ssh"],
            ["--permanent", "--list-all"],
        ]
        for argv in bad:
            self.assertIsNone(mod.parse_argv(argv), argv)


class FileTests(unittest.TestCase):
    def test_elements_file(self):
        self.assertEqual(mod.elements_file([]), "")
        self.assertEqual(mod.elements_file([9100]), "elements = { 9100 }\n")
        self.assertEqual(mod.elements_file({29443, 443, 9100}), "elements = { 443, 9100, 29443 }\n")

    def test_dedup(self):
        ports = [9928, 9928, 9928, 9928, 9928, 9928]
        self.assertEqual(mod.elements_file(ports), "elements = { 9928 }\n")
        self.assertIn("add element inet nixos-fw cephadm-ports { 9928 }\n", mod.load_script(ports))

    def test_load_script(self):
        self.assertEqual(mod.load_script([]), "flush set inet nixos-fw cephadm-ports\n")
        self.assertEqual(
            mod.load_script([2049, 443]),
            "flush set inet nixos-fw cephadm-ports\nadd element inet nixos-fw cephadm-ports { 443, 2049 }\n",
        )

    def test_set_elements(self):
        listing = json.dumps({"nftables": [{"set": {"elem": [1, {"range": [3, 5]}, {"elem": {"val": 9}}]}}]})
        self.assertEqual(mod.set_elements(listing), {1, 3, 4, 5, 9})
        self.assertEqual(mod.set_elements(json.dumps({"nftables": [{"set": {}}]})), set())


class ShimTests(Case):
    def test_add_query_remove(self):
        self.assertEqual(self.shim("--permanent", "--query-port", "9928/tcp"), (1, "no"))
        self.assertEqual(self.shim("--permanent", "--add-port", "9928/tcp"), (0, "success"))
        self.assertEqual(self.shim("--permanent", "--query-port", "9928/tcp"), (0, "yes"))
        self.assertEqual(self.nft.live, {9928})
        self.assertEqual(self.file(), "elements = { 9928 }\n")
        self.assertEqual(self.shim("--permanent", "--remove-port", "9928/tcp"), (0, "success"))
        self.assertEqual(self.nft.live, set())
        self.assertEqual(self.file(), "")
        self.assertEqual(self.shim("--permanent", "--query-port", "9928/tcp"), (1, "no"))

    def test_add_is_one_transaction_and_idempotent(self):
        self.shim("--permanent", "--add-port", "9928/tcp")
        self.shim("--permanent", "--add-port", "443/tcp")
        self.assertEqual(len(self.nft.scripts), 2)
        self.assertEqual(self.nft.scripts[1].count("flush set"), 1)
        self.assertEqual(self.shim("--permanent", "--add-port", "443/tcp"), (0, "success"))
        self.assertEqual(len(self.nft.scripts), 2)  # nothing to change
        self.assertEqual(self.nft.live, {443, 9928})
        self.assertEqual(self.file(), "elements = { 443, 9928 }\n")

    def test_no_temporary_file_matches_the_include_glob(self):
        self.shim("--permanent", "--add-port", "443/tcp")
        names = sorted(os.listdir(self.run_dir))
        self.assertEqual(names, ["lock", "ports.nft"])

    def test_remove_keeps_a_recorded_port(self):
        self.nft.live = {443, 9928}
        self.meta("fsid", "mgr.a", {"ports": [9928]})
        self.meta("fsid", "mgr.b", {"ports": [9928, 443]})
        self.assertEqual(self.shim("--permanent", "--remove-port", "9928/tcp"), (0, "success"))
        self.assertEqual(self.nft.live, {443, 9928})
        self.assertTrue(any("keeping port 9928" in m for m in self.logs), self.logs)
        os.remove(os.path.join(self.ceph, "fsid", "mgr.a", "unit.meta"))
        os.remove(os.path.join(self.ceph, "fsid", "mgr.b", "unit.meta"))
        self.meta("fsid", "mgr.b", {"ports": [443]})
        self.assertEqual(self.shim("--permanent", "--remove-port", "9928/tcp"), (0, "success"))
        self.assertEqual(self.nft.live, {443})

    def test_removed_daemon_dir_does_not_keep_a_port(self):
        self.nft.live = {9928}
        self.meta("fsid/removed", "mgr.a_2026-12-01", {"ports": [9928]})  # one level deeper than the glob
        self.shim("--permanent", "--remove-port", "9928/tcp")
        self.assertEqual(self.nft.live, set())

    def test_remove_keeps_a_port_while_a_unit_meta_is_unreadable(self):
        self.nft.live = {9928}
        self.meta("fsid", "mgr.a", "{not json")
        self.assertEqual(self.shim("--permanent", "--remove-port", "9928/tcp"), (0, "success"))
        self.assertEqual(self.nft.live, {9928})

    def test_services(self):
        self.assertEqual(self.shim("--permanent", "--query-service", "ceph-mon"), (0, "yes"))
        self.assertEqual(self.shim("--permanent", "--query-service", "ceph"), (0, "yes"))
        self.assertEqual(self.shim("--permanent", "--query-service", "nfs"), (1, "no"))
        # an undeclared service only warns: cephadm would raise after the daemon started
        self.nft.live = {443}
        rc, out = self.shim("--permanent", "--add-service", "nfs")
        self.assertEqual((rc, out), (0, "success"))
        self.assertEqual(
            self.logs, [
                "warning: nfs: 2049/tcp is not declared; declare it in networking.firewall.allowedTCPPorts"
                " (ceph-nix ADR 0021)"
            ]
        )
        self.assertEqual(self.nft.live, {443})
        self.assertEqual(self.nft.scripts, [])
        self.logs.clear()
        self.assertEqual(self.shim("--permanent", "--add-service", "ceph-mon"), (0, "success"))
        self.assertEqual(self.logs, [])  # declared: nothing to warn about

    def test_reload_and_unsupported(self):
        self.assertEqual(self.shim("--reload"), (0, ""))
        for argv in (["--state"], ["--permanent", "--add-port", "1/udp"], ["--zone=public", "--add-port", "1/tcp"]):
            self.assertEqual(self.shim(*argv)[0], 2)
        self.assertTrue(any(m.startswith("unsupported: ") for m in self.logs), self.logs)
        self.assertEqual(self.nft.scripts, [])

    def test_nft_failure_is_an_error_and_restores_the_file(self):
        self.shim("--permanent", "--add-port", "443/tcp")
        real = self.nft.__call__

        def fail_on_load(args, stdin=None):
            if args[:1] == ["-f"]:
                raise mod.FirewallError("boom")
            return real(args, stdin)

        self.nft = mock.Mock(side_effect=fail_on_load)
        self.assertEqual(self.shim("--permanent", "--add-port", "9928/tcp")[0], 3)
        self.assertEqual(self.file(), "elements = { 443 }\n")


class RefillTests(Case):
    def test_union_of_unit_meta(self):
        self.nft.live = {1234}  # stale: not in any unit.meta
        self.meta("fsid", "mgr.a", {"ports": [443, 29443]})
        self.meta("fsid", "nfs.b", {"ports": [2049, 9587, 31311]})
        self.meta("fsid", "mon.c", {"ports": []})
        self.meta("fsid", "osd.0", {"service_name": "osd"})  # no ports key
        self.meta("fsid", "mgr.d", {"ports": [9928, 9928, 9928, 9928, 9928, 9928]})
        self.meta("fsid/removed", "mgr.old_2026-12-01", {"ports": [8080]})
        self.fw.refill()
        self.assertEqual(self.nft.live, {443, 29443, 2049, 9587, 31311, 9928})
        self.assertEqual(self.file(), "elements = { 443, 2049, 9587, 9928, 29443, 31311 }\n")
        self.assertEqual(self.logs[-1], "set is now [443, 2049, 9587, 9928, 29443, 31311]")

    def test_nothing_recorded_empties_the_set(self):
        self.nft.live = {1234}
        self.fw.refill()
        self.assertEqual(self.nft.live, set())
        self.assertEqual(self.file(), "")

    def test_unreadable_unit_meta_closes_nothing(self):
        self.nft.live = {1234, 443}
        self.meta("fsid", "mgr.a", {"ports": [9100]})
        self.meta("fsid", "mgr.b", "{truncated")
        self.meta("fsid", "mgr.c", {"ports": "9100"})  # parses, but is no port list
        self.fw.refill()
        self.assertEqual(self.nft.live, {1234, 443, 9100})
        self.assertEqual(sum("warning: skipping" in m for m in self.logs), 2, self.logs)

    def test_main_refill_and_error_exit(self):
        env = {
            "CEPHADM_FIREWALL_RUNDIR": self.run_dir,
            "CEPHADM_FIREWALL_CEPHDIR": self.ceph,
            "CEPHADM_FIREWALL_SERVICES": json.dumps(SERVICES),
            "CEPHADM_FIREWALL_HINTS": json.dumps(HINTS),
        }
        self.meta("fsid", "mgr.a", {"ports": [9100]})
        with mock.patch.dict(os.environ, env), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(mod.main(["refill"]), 0)
            self.assertEqual(self.nft.live, {9100})
            self.nft.fail = True
            self.assertEqual(mod.main(["refill"]), 3)
            self.assertEqual(mod.main(["shim", "--permanent", "--add-port", "1/tcp"]), 3)
            self.assertEqual(mod.main(["shim", "--state"]), 2)
            self.assertEqual(mod.main(["bogus"]), 2)


if __name__ == "__main__":
    unittest.main()
