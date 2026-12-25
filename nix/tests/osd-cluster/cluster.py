# Bootstrap and helpers of osd-cluster.nix, appended to driver-prelude.py (`S`, `wait`, `j`, `mon_json`, `PYRADOS`,
# `MON_JSON`; `P` holds the parameters from Nix). The test's driver is appended to this file.
import uuid

OSDS = list(range(P["osds"]))


def dump():
    return j("ceph osd dump")


def pool(name, d=None):
    return next(p for p in (d or dump())["pools"] if p["pool_name"] == name)


def pg_stats(name):
    out = j(f"ceph pg ls-by-pool {name}")
    return {s["pgid"]: s for s in (out["pg_stats"] if isinstance(out, dict) else out)}


def flags(state):
    return set(state.split("+"))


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
S.succeed(PYRADOS, MON_JSON)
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
