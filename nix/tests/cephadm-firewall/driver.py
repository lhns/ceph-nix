"""Drives the real cephadmlib of a Ceph track the way cephadm's deploy and rm-daemon do (VM test of ADR 0021).

    driver.py SRC_DIR... COMMAND [ARG...]

SRC_DIR: src/cephadm and src/python-common of the patched Ceph source (the latter is on the path for Umbrella).
    probe                 Firewalld(ctx): logs "firewalld ready" when cephadm finds the shim and the unit
    open PORT...          open_ports(ports) and apply_rules(), as deploy does
    close PORT...         close_ports(ports) and apply_rules(), as rm-daemon does
    update TYPE           update_firewalld(ctx, daemon form of TYPE: mon, mgr, mds, osd, crash or nfs)
The log goes to stderr at debug level. A RuntimeError of cephadm is printed and exits 1.
"""
import logging
import sys

args = sys.argv[1:]
while args and args[0].startswith("/"):
    sys.path.insert(0, args.pop(0))
logging.basicConfig(stream=sys.stderr, level=logging.DEBUG, format="%(levelname)s %(name)s: %(message)s")

from cephadmlib.context import CephadmContext  # noqa: E402
from cephadmlib.daemon_identity import DaemonIdentity  # noqa: E402
from cephadmlib.daemons.ceph import OSD, Ceph  # noqa: E402
from cephadmlib.daemons.nfs import NFSGanesha  # noqa: E402
from cephadmlib.firewalld import Firewalld, update_firewalld  # noqa: E402

FSID = "00000000-0000-4000-8000-000000000001"
ctx = CephadmContext()


def daemon(kind):
    if kind == "nfs":
        return NFSGanesha(ctx, FSID, "a", {"pool": ".nfs", "files": dict.fromkeys(NFSGanesha.required_files, "")})
    ident = DaemonIdentity(FSID, kind, "a" if kind != "osd" else "0")
    return (OSD if kind == "osd" else Ceph).create(ctx, ident)


cmd, rest = args[0], args[1:]
try:
    if cmd == "probe":
        print("available" if Firewalld(ctx).available else "unavailable")
    elif cmd in ("open", "close"):
        fw = Firewalld(ctx)
        ports = [int(p) for p in rest]
        (fw.open_ports if cmd == "open" else fw.close_ports)(ports)
        fw.apply_rules()
    elif cmd == "update":
        update_firewalld(ctx, daemon(rest[0]))
    else:
        sys.exit("unknown command %s" % cmd)
except RuntimeError as e:
    print("RuntimeError: %s" % e)
    sys.exit(1)
