# Driver of mon-routed-eperm (NixOS test driver; `P` holds the parameters from Nix). Three cephx mons on one IP, one
# memstore OSD. Two clients pinned to mon c loop snap create/remove (pool ops the peon forwards to the leader) while
# the leader (mon a, rank 0) is SIGSTOPped for 20 s: the peons time out the lease, elect mon b, and mon c re-sends its
# unanswered forwards (Monitor::resend_routed_requests). On SIGCONT mon a wins again: a second election and re-send.
import re
import time
import uuid

S = server  # noqa: F821 (the test driver defines the node)
MONS = ["a", "b", "c"]
CLIENTS = {"rt": "profile rbd", "rtctl": "allow *"}  # name -> mon caps; rtctl is the control
THREADS = 8
STOP = "/run/rt.stop"
W = "/run/pyrados /etc/mon-routed-eperm/workload.py"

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


def wait(pred, what, timeout=300, step=2):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return
        time.sleep(step)
    raise Exception(f"timeout ({timeout} s) waiting for {what}")


def quorum():
    rc, out = S.execute("timeout 30 ceph --connect-timeout 10 quorum_status -f json 2>/dev/null")
    try:
        return json.loads(out) if rc == 0 else {}
    except ValueError:
        return {}


def full_quorum():
    q = quorum()
    return len(q.get("quorum", [])) == 3 and q.get("quorum_leader_name") == "a"


def count(pattern, files):
    """Lines of the files matching an extended regex."""
    return int(S.succeed(f"cat {files} | grep -cE '{pattern}' || true").strip() or 0)


# --- cluster ---------------------------------------------------------------------------------------------------------

start_all()
S.wait_for_unit("multi-user.target")
S.succeed(
    "mkdir -p /var/log/ceph /run/ceph " + " ".join(f"/var/lib/ceph/mon/ceph-{m}" for m in MONS),
    "ceph-authtool --create-keyring /tmp/mon.keyring --gen-key -n mon. --cap mon 'allow *'",
    "ceph-authtool --create-keyring /etc/ceph/ceph.client.admin.keyring --gen-key -n client.admin"
    " --cap mon 'allow *' --cap osd 'allow *' --cap mgr 'allow *' --cap mds 'allow *'",
    "ceph-authtool /tmp/mon.keyring --import-keyring /etc/ceph/ceph.client.admin.keyring",
    "monmaptool --create "
    + " ".join(f"--addv {m} '{P['mons'][m]}'" for m in MONS)
    + f" --fsid {P['fsid']} /tmp/monmap",
    "monmaptool --print /tmp/monmap",
)
for m in MONS:
    S.succeed(f"ceph-mon --mkfs -i {m} --monmap /tmp/monmap --keyring /tmp/mon.keyring")
    S.succeed(f"systemd-run --unit=ceph-mon-{m} --property=Restart=no ceph-mon -f -i {m}")
wait(full_quorum, "3 mons in quorum, mon a leading", 180)
# each mon binds its monmap address
print(S.succeed("ss -ltnp | grep ceph-mon || true"))
for m in MONS:
    port = re.search(r"v2:[^:]+:([0-9]+)", P["mons"][m]).group(1)
    S.succeed(f"ss -ltn | grep -q ':{port} '")
S.succeed(PYRADOS)

u = str(uuid.uuid4())
S.succeed(
    "mkdir -p /var/lib/ceph/osd/ceph-0",
    f"ceph osd new {u}",
    # the key first: --mkfs fetches its config from the mons, which needs cephx
    "ceph auth get-or-create osd.0 osd 'allow *' mon 'allow profile osd' mgr 'allow profile osd'"
    " -o /var/lib/ceph/osd/ceph-0/keyring",
    f"ceph-osd -i 0 --mkfs --osd-uuid {u}",
    "systemd-run --unit=ceph-osd-0 --property=Restart=no ceph-osd -f -i 0",
)
S.wait_until_succeeds("ceph osd stat -f json | grep -q '\"num_up_osds\":1'", timeout=300)
S.succeed(
    "ceph osd pool create rt 8 8",
    "ceph osd pool application enable rt rbd",
)
# no mgr: PG states are not reported; a write shows the PGs are active
S.wait_until_succeeds("timeout 30 rados -p rt put probe /etc/hostname", timeout=300)
for n, caps in CLIENTS.items():
    S.succeed(
        f"ceph auth get-or-create client.{n} mon '{caps}' osd 'profile rbd pool=rt' -o /etc/ceph/ceph.client.{n}.keyring"
    )
print(S.succeed("ceph -s; ceph auth ls 2>/dev/null | grep -A3 '^client.rt' | grep -v key"))

# --- workloads, pinned to mon c --------------------------------------------------------------------------------------

S.succeed(f"rm -f {STOP}")
for n in CLIENTS:
    S.succeed(
        f"systemd-run --unit=rt-wl-{n} --property=Restart=no --property=RemainAfterExit=yes "
        f"{W} {n} c {THREADS} {STOP} /run/rt-{n}.out"
    )
for n in CLIENTS:
    wait(lambda n=n: S.succeed(f"grep -c ^PINNED /run/rt-{n}.out || true").strip() == "1", f"client.{n} pinned to mon c", 600, 3)
    print(S.succeed(f"head -n1 /run/rt-{n}.out"))
time.sleep(10)
for n in CLIENTS:
    assert int(S.succeed(f"wc -l < /run/rt-{n}.out")) > 10, f"client.{n} does no ops"

# --- leader stop/resume cycles ---------------------------------------------------------------------------------------

for i in range(1, P["cycles"] + 1):
    with subtest(f"cycle {i}: SIGSTOP mon a for 20 s"):
        pid = S.succeed("systemctl show -p MainPID --value ceph-mon-a").strip()
        S.succeed("systemctl kill -s SIGSTOP --kill-whom=main ceph-mon-a")
        assert "T" in S.succeed(f"ps -o stat= -p {pid}"), "mon a did not stop"
        time.sleep(20)
        S.succeed("systemctl kill -s SIGCONT --kill-whom=main ceph-mon-a")
        wait(full_quorum, "3 mons in quorum, mon a leading again", 180)
        time.sleep(15)

S.succeed(f"touch {STOP}")
for n in CLIENTS:
    wait(
        lambda n=n: S.succeed(f"systemctl show -p SubState --value rt-wl-{n}").strip() in ("exited", "failed", "dead"),
        f"workload {n} to exit",
        300,
    )

# --- evaluation ------------------------------------------------------------------------------------------------------

resent = count(r" resend to mon\.[0-9]+ tid [0-9]+ pool_op", "/var/log/ceph/ceph-mon.c.log")
insufficient = {m: count("insufficient privileges", f"/var/log/ceph/ceph-mon.{m}.log") for m in MONS}
stats = {}
for n in CLIENTS:
    ops = errs = other = 0
    for line in S.succeed(f"cat /run/rt-{n}.out").splitlines():
        f = line.split()
        if len(f) != 5 or f[0] in ("PINNED", "END"):
            continue
        ops += 1
        rc = int(f[3])
        if rc == -1:
            errs += 1
        elif rc != 0:
            other += 1
    stats[n] = (ops, errs, other)
    print(S.succeed(f"tail -n1 /run/rt-{n}.out"))
print(
    f"RESULT mon-routed-eperm resent_pool_ops={resent} "
    + " ".join(f"client.{n}: ops={o} eperm={e} other_errors={x}" for n, (o, e, x) in stats.items())
    + f" insufficient_privileges={insufficient}"
)

assert resent > 0, "test did not exercise the re-send path (no ' resend to mon.N tid N pool_op' in mon.c's log)"
assert stats["rtctl"][1:] == (0, 0), f"control client.rtctl (allow *) failed: {stats['rtctl']}"
assert stats["rt"][1] == 0, f"client.rt (profile rbd): {stats['rt'][1]} EPERM on a re-sent pool op"
assert stats["rt"][2] == 0, f"client.rt (profile rbd): {stats['rt'][2]} other failures"
assert not any(insufficient.values()), f"'insufficient privileges' in mon logs: {insufficient}"
for m in MONS:
    S.succeed(f"systemctl is-active ceph-mon-{m}")
for n in CLIENTS:
    S.succeed(f"test \"$(systemctl show -p ExecMainStatus --value rt-wl-{n})\" = 0")
    S.succeed(f"test \"$(systemctl show -p Result --value rt-wl-{n})\" = success")
print("RESULT mon-routed-eperm passed")
