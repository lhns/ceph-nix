# Bootstrap and helpers of osd-cluster.nix (NixOS test driver; `P` holds the parameters from Nix). The test's driver
# is appended to this file.
import time
import uuid

OSDS = list(range(P["osds"]))
S = server  # noqa: F821 (the test driver defines the node)


def j(cmd):
    # the CLI's stdout is JSON; once in a long poll it came back garbled (two lines, cut off): read it again
    for attempt in range(5):
        out = S.succeed(cmd + " -f json 2>/dev/null")
        try:
            return json.loads(out)
        except ValueError:
            print(f"unparsable output of {cmd!r} (attempt {attempt + 1}): {out[:200]!r}")
            time.sleep(1)
    raise Exception(f"no JSON from {cmd!r}")


def dump():
    return j("ceph osd dump")


def pool(name, d=None):
    return next(p for p in (d or dump())["pools"] if p["pool_name"] == name)


def pg_stats(name):
    out = j(f"ceph pg ls-by-pool {name}")
    return {s["pgid"]: s for s in (out["pg_stats"] if isinstance(out, dict) else out)}


def flags(state):
    return set(state.split("+"))


def wait(pred, what, timeout=600, step=2):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return
        time.sleep(step)
    raise Exception(f"timeout ({timeout} s) waiting for {what}")


def up_osds():
    s = j("ceph osd stat")
    return s.get("osdmap", s)["num_up_osds"]


def clean(name):
    p = pool(name)
    st = pg_stats(name)
    return (
        p["pg_num_pending"] == p["pg_num"]
        and len(st) == p["pg_num"]
        and all(s["state"] == "active+clean" for s in st.values())
    )


def crashed_osds():
    """OSDs whose log has an assert or a fatal signal."""
    out = S.succeed("grep -lE 'FAILED (ceph_)?assert|Caught signal' /var/log/ceph/ceph-osd.*.log || true")
    return sorted(int(f.rsplit(".", 2)[-2]) for f in out.split())


# `/run/pyrados SCRIPT ARGS...`: Python with the rados module of the Ceph package (its CLI's interpreter)
PYRADOS = r"""
set -eu
c=$(readlink -f "$(command -v ceph)")
w="$(dirname "$c")/.ceph-wrapped"; [ -e "$w" ] || w=$c
py=$(head -n1 "$w" | sed 's/^#! *//; s/ .*//')
so=$(find /nix/store -maxdepth 7 -name 'rados.cpython-*.so' | head -n1)
cat > /run/pyrados <<EOS
#!/bin/sh
PYTHONPATH=$(dirname "$so") exec $py "\$@"
EOS
chmod +x /run/pyrados
"""


def mon_json(cmd):
    """A mon command as JSON (for vars the CLI's own command list does not take, e.g. pg_num_actual)."""
    S.succeed("/run/pyrados /run/mon-json.py " + json.dumps(json.dumps(cmd)))


MON_JSON_PY = r"""
import rados, sys
c = rados.Rados(conffile="/etc/ceph/ceph.conf"); c.connect()
rc, out, err = c.mon_command(sys.argv[1], b"")
print(rc, err); sys.exit(1 if rc else 0)
"""


def osd_start(o):
    S.succeed(f"systemd-run --unit=ceph-osd-{o} --property=Restart=no ceph-osd -f -i {o}")


def osd_restart(o):
    """Stop and start one OSD (a transient unit cannot be restarted in place once it stopped)."""
    S.succeed(f"systemctl stop ceph-osd-{o}; systemctl reset-failed ceph-osd-{o} 2>/dev/null || true")
    osd_start(o)


def final_checks():
    for u in ["ceph-mon-a", "ceph-mgr-x"] + [f"ceph-osd-{o}" for o in OSDS]:
        S.succeed(f"systemctl is-active {u}")
    assert up_osds() == len(OSDS)
    assert not crashed_osds(), f"OSD asserts or signals: {crashed_osds()}"


# --- cluster ---------------------------------------------------------------------------------------------------------

start_all()
S.wait_for_unit("multi-user.target")
S.succeed(
    "mkdir -p /var/lib/ceph/mon/ceph-a /var/lib/ceph/mgr/ceph-x /var/log/ceph /run/ceph",
    "ceph-authtool --create-keyring /tmp/mon.keyring --gen-key -n mon. --cap mon 'allow *'",
    f"monmaptool --create --addv a '[v2:{P['ip']}:3300,v1:{P['ip']}:6789]' --fsid {P['fsid']} /tmp/monmap",
    "ceph-mon --mkfs -i a --monmap /tmp/monmap --keyring /tmp/mon.keyring",
    "systemd-run --unit=ceph-mon-a ceph-mon -f -i a",
)
S.wait_until_succeeds("ceph --connect-timeout 10 mon stat", timeout=180)
S.succeed("systemd-run --setenv=PATH=$PATH --unit=ceph-mgr-x ceph-mgr -f -i x")
S.succeed(PYRADOS, f"cat > /run/mon-json.py <<'EOF'\n{MON_JSON_PY}\nEOF")
for o in OSDS:
    u = str(uuid.uuid4())
    S.succeed(
        f"mkdir -p /var/lib/ceph/osd/ceph-{o}",
        f"ceph osd new {u}",
        f"ceph-osd -i {o} --mkfs --osd-uuid {u}",
    )
    osd_start(o)
wait(lambda: up_osds() == len(OSDS), "all OSDs up", 600)
wait(lambda: j("ceph mgr stat")["available"], "an active mgr", 300)
S.succeed("ceph osd set noautoscale")
S.wait_until_succeeds("ceph balancer off", timeout=300)
print(S.succeed("ceph versions; ceph -s; ceph osd df"))
