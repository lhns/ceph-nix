#!/usr/bin/env python3
"""cephadm-firewall: the firewall-cmd shim and the refill of nix/modules/cephadm-firewall.nix (ADR 0021).

    cephadm-firewall shim ARGV...   what cephadm calls as `firewall-cmd`
    cephadm-firewall refill         set the port set to the ports of /var/lib/ceph/*/*/unit.meta

The set is `inet nixos-fw cephadm-ports`. Every change runs under a lock, writes /run/cephadm-firewall/ports.nft
(read by the next load of the NixOS firewall, which recreates the table) and loads the set in one nft transaction.
Exit codes of the shim: 0 yes/done, 1 no, 2 call not supported, 3 nft or file error.
Python 3.9, standard library only. Configuration comes from the environment (set by the Nix wrappers):
CEPHADM_FIREWALL_NFT, _SERVICES (JSON {service: bool}), _LOGGER; _RUNDIR and _CEPHDIR for tests.
"""
import fcntl
import glob
import json
import os
import subprocess
import sys
import tempfile

TABLE = ("inet", "nixos-fw")
SET = "cephadm-ports"
SERVICES = ("ceph-mon", "ceph", "nfs")
# what a host must declare for each firewalld service of cephadm, as the warning of --add-service names it
SERVICE_PORTS = {
    "ceph-mon": "3300/tcp and 6789/tcp are not declared; declare them in networking.firewall.allowedTCPPorts",
    "ceph": "6800-7300/tcp are not declared; declare them in networking.firewall.allowedTCPPortRanges",
    "nfs": "ports 2049/tcp are not declared; declare them in networking.firewall.allowedTCPPorts",
}
EX_NO, EX_UNSUPPORTED, EX_ERROR = 1, 2, 3


class FirewallError(Exception):
    pass


def parse_port(arg):
    """'9928/tcp' -> 9928; None for anything else (udp, a range, 0, 70000, '+1')."""
    num, sep, proto = arg.partition("/")
    if sep != "/" or proto != "tcp" or not num.isascii() or not num.isdigit():
        return None
    port = int(num)
    return port if 1 <= port <= 65535 else None


def parse_argv(argv):
    """The calls cephadm makes: ('query-port', 9928), ('add-service', 'nfs'), ('reload', None); None if unsupported."""
    if argv == ["--reload"]:
        return ("reload", None)
    if len(argv) != 3 or argv[0] != "--permanent":
        return None
    op, arg = argv[1], argv[2]
    if op in ("--query-port", "--add-port", "--remove-port"):
        port = parse_port(arg)
        return (op[2:], port) if port is not None else None
    if op in ("--query-service", "--add-service") and arg in SERVICES:
        return (op[2:], arg)
    return None


def elements_file(ports):
    """Content of ports.nft: `elements = { }` is a syntax error, so an empty set is an empty file."""
    ports = sorted(set(ports))
    return "elements = { %s }\n" % ", ".join(map(str, ports)) if ports else ""


def load_script(ports):
    """The one nft transaction that makes the live set equal to ports."""
    ports = sorted(set(ports))
    script = "flush set %s %s %s\n" % (*TABLE, SET)
    if ports:
        script += "add element %s %s %s { %s }\n" % (*TABLE, SET, ", ".join(map(str, ports)))
    return script


def set_elements(listing):
    """Ports of `nft -j list set`. An element is a number, {'range': [a, b]} or {'elem': {'val': n, ...}}."""
    ports = set()
    for item in json.loads(listing).get("nftables", []):
        for el in item.get("set", {}).get("elem", []):
            if isinstance(el, dict) and "elem" in el:
                el = el["elem"].get("val")
            if isinstance(el, dict) and "range" in el:
                ports.update(range(el["range"][0], el["range"][1] + 1))
            elif isinstance(el, int):
                ports.add(el)
            else:
                raise FirewallError("unexpected element in the set: %r" % (el,))
    return ports


def meta_ports(cephdir):
    """(ports recorded by the daemons' unit.meta, {unit.meta that could not be read: reason}).

    Exactly <fsid>/<daemon>/unit.meta: a removed daemon's directory moves to <fsid>/removed/<daemon>_<date>/."""
    ports, bad = set(), {}
    for path in sorted(glob.glob(os.path.join(cephdir, "*", "*", "unit.meta"))):
        try:
            with open(path, encoding="utf-8") as f:
                listed = json.load(f).get("ports") or []
            if not all(isinstance(p, int) and not isinstance(p, bool) and 1 <= p <= 65535 for p in listed):
                raise ValueError("ports is not a list of ports")
            ports.update(listed)
        except (OSError, ValueError, AttributeError, TypeError) as e:
            bad[path] = str(e)
    return ports, bad


class Firewall:
    def __init__(self, nft, rundir, cephdir, services, log):
        self.nft, self.rundir, self.cephdir, self.services, self.log = nft, rundir, cephdir, services, log
        self.file = os.path.join(rundir, "ports.nft")

    def run_nft(self, args, stdin=None):
        try:
            p = subprocess.run([self.nft] + args, input=stdin, capture_output=True, text=True, check=False)
        except OSError as e:
            raise FirewallError("cannot run nft: %s" % e)
        if p.returncode:
            raise FirewallError("nft %s failed (%d): %s" % (" ".join(args), p.returncode, p.stderr.strip()))
        return p.stdout

    def live(self):
        return set_elements(self.run_nft(["-j", "list", "set", *TABLE, SET]))

    def write_file(self, ports):
        os.makedirs(self.rundir, mode=0o755, exist_ok=True)
        # the temporary name must not match the glob "*.nft" of the include
        fd, tmp = tempfile.mkstemp(prefix=".ports.", suffix=".tmp", dir=self.rundir)
        try:
            with os.fdopen(fd, "w") as f:
                f.write(elements_file(ports))
                f.flush()
                os.fsync(f.fileno())
            os.chmod(tmp, 0o644)
            os.replace(tmp, self.file)
        except BaseException:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

    def locked(self):
        os.makedirs(self.rundir, mode=0o755, exist_ok=True)
        lock = open(os.path.join(self.rundir, "lock"), "a+")
        fcntl.flock(lock, fcntl.LOCK_EX)
        return lock  # the lock ends with the file object (`with` closes it)

    def apply(self, ports, current):
        """File first, so a firewall reload between the two steps loads the new ports too; then the live set."""
        ports = sorted(set(ports))
        try:
            self.write_file(ports)
            self.run_nft(["-f", "-"], load_script(ports))
        except (OSError, FirewallError) as e:
            try:
                self.write_file(current)
            except OSError:
                pass
            raise FirewallError(str(e))
        self.log("set is now %s" % (ports,))

    def add(self, port):
        with self.locked():
            current = self.live()
            if port not in current:
                self.apply(current | {port}, current)

    def remove(self, port):
        with self.locked():
            current = self.live()
            recorded, bad = meta_ports(self.cephdir)
            if port in recorded or bad:
                # an unreadable unit.meta may list it: keep the port rather than break a running daemon
                self.log("keeping port %d: %s" % (port, "a unit.meta lists it" if port in recorded else "unreadable unit.meta"))
            elif port in current:
                self.apply(current - {port}, current)

    def refill(self):
        with self.locked():
            current = self.live()
            ports, bad = meta_ports(self.cephdir)
            for path, why in bad.items():
                self.log("warning: skipping %s: %s" % (path, why))
            # a file that cannot be read may hold ports: nothing leaves the set then
            self.apply(ports | current if bad else ports, current)

    def shim(self, argv):
        call = parse_argv(argv)
        if call is None:
            self.log("unsupported: %s" % argv)
            return EX_UNSUPPORTED
        op, arg = call
        try:
            if op == "reload":
                return 0
            if op == "query-service":
                ok = bool(self.services.get(arg))
                print("yes" if ok else "no")
                return 0 if ok else EX_NO
            if op == "add-service":
                # Not an error: cephadm raises after the daemon has started, which leaves a stray daemon and a failed
                # placement. The port stays closed and the warning says what to declare.
                if not self.services.get(arg):
                    self.log("warning: %s: %s (ceph-nix ADR 0021)" % (arg, SERVICE_PORTS[arg]))
                print("success")
                return 0
            if op == "query-port":
                ok = arg in self.live()
                print("yes" if ok else "no")
                return 0 if ok else EX_NO
            {"add-port": self.add, "remove-port": self.remove}[op](arg)
            print("success")
            return 0
        except (OSError, FirewallError) as e:
            self.log("error: %s" % e)
            return EX_ERROR


def make_logger(logger_bin):
    """stderr, and the journal through logger(1) (best effort)."""

    def log(msg):
        print("cephadm-firewall: %s" % msg, file=sys.stderr, flush=True)
        if logger_bin:
            try:
                subprocess.run([logger_bin, "-t", "cephadm-firewall", "-p", "daemon.info", msg], check=False)
            except OSError:
                pass

    return log


def from_env(env=os.environ):
    return Firewall(
        env.get("CEPHADM_FIREWALL_NFT", "nft"),
        env.get("CEPHADM_FIREWALL_RUNDIR", "/run/cephadm-firewall"),
        env.get("CEPHADM_FIREWALL_CEPHDIR", "/var/lib/ceph"),
        json.loads(env.get("CEPHADM_FIREWALL_SERVICES", "{}")),
        make_logger(env.get("CEPHADM_FIREWALL_LOGGER")),
    )


def main(argv):
    if argv and argv[0] == "shim":
        return from_env().shim(argv[1:])
    if argv == ["refill"]:
        fw = from_env()
        try:
            fw.refill()
        except (OSError, FirewallError) as e:
            fw.log("error: %s" % e)
            return EX_ERROR
        return 0
    print(__doc__, file=sys.stderr)
    return EX_UNSUPPORTED


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
