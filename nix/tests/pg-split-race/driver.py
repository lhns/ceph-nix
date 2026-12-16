# Driver of pg-split-race (appended to osd-cluster/cluster.py): a reproduction attempt of the abort
# `OSDShard::register_and_wake_split_child: ceph_assert(p != pg_slots.end())` from `OSD::_finish_splits`, seen once on
# a freshly added OSD while the autoscaler split a new pool from 1 to 129 and then 256 PGs during remapping.
# Each cycle creates a pool with one PG and some objects, then raises pg_num_actual and pgp_num_actual in quick steps
# (1 -> 17 -> 129 -> 256; the mgr is stopped meanwhile so that it does not move them back towards the target), while
# one OSD comes back in (PGs instantiated on it by peering), another is restarted (PGs loaded from disk), snapshots on a
# side pool add osdmap epochs, and the previous cycle's pool is deleted (PG removal). After `cycles` cycles the test
# fails if any OSD asserted; the in-memory log at debug_osd 10 is dumped with an abort, so a hit shows the priming and
# clearing of the child's slot.
import random

CYCLES = P["cycles"]
STEPS = [17, 129, 256]
rnd = random.Random(P.get("seed", 1))
seen = {}  # osd -> asserts counted so far
hits = []  # (cycle, osd)
children = 0


def asserts():
    out = S.succeed("grep -cE 'FAILED (ceph_)?assert' /var/log/ceph/ceph-osd.*.log || true")
    return {int(f.rsplit(".", 2)[-2]): int(c) for f, c in (line.rsplit(":", 1) for line in out.split())}


def check_crashes(cycle):
    for o, c in asserts().items():
        if c > seen.get(o, 0):
            seen[o] = c
            hits.append((cycle, o))
            print(f"HIT cycle {cycle} osd.{o}")
            print(S.succeed(
                f"grep -nE 'FAILED (ceph_)?assert|register_and_wake_split_child|priming|unprime|clearing"
                f"|_finish_splits|should create|split_pgs|splitting' /var/log/ceph/ceph-osd.{o}.log | tail -n 400"))
            S.succeed(f"systemctl is-active ceph-osd-{o} || true")
            osd_restart(o)


def mgr_stop():
    S.succeed("systemctl stop ceph-mgr-x; systemctl reset-failed ceph-mgr-x 2>/dev/null || true")


def mgr_start():
    S.succeed("systemd-run --setenv=PATH=$PATH --unit=ceph-mgr-x ceph-mgr -f -i x")
    wait(lambda: j("ceph mgr stat")["available"], "an active mgr", 300)


S.succeed(
    "ceph osd pool create churn 8 8 >/dev/null",
    "systemd-run --setenv=PATH=$PATH --unit=churn bash -c "
    "'i=0; while :; do ceph osd pool mksnap churn s$i >/dev/null 2>&1; "
    "ceph osd pool rmsnap churn s$((i-3)) >/dev/null 2>&1; i=$((i+1)); sleep 0.3; done'",
)
prev = None
for cycle in range(CYCLES):
    name = f"split{cycle}"
    out_osd, restart_osd = rnd.sample(OSDS, 2)
    S.succeed(f"ceph osd out {out_osd}")
    S.succeed(f"ceph osd pool create {name} 1 1 >/dev/null", f"ceph osd pool application enable {name} rados")
    wait(lambda: clean(name), f"{name} clean", 300)
    S.succeed(f"rados -p {name} bench 5 write -b 4096 -t 16 --no-cleanup >/dev/null")
    mgr_stop()
    last = 1
    for k, n in enumerate(STEPS):
        mon_json({"prefix": "osd pool set", "pool": name, "var": "pg_num_actual", "val": str(n)})
        # the next epoch moves placement too: PGs created by peering while the OSDs consume the split epochs
        mon_json({"prefix": "osd pool set", "pool": name, "var": "pgp_num_actual", "val": str(n)})
        children += n - last
        last = n
        if k == 0:
            S.succeed(f"ceph osd in {out_osd}")
        if k == 1:
            osd_restart(restart_osd)
            if prev:
                S.succeed(f"ceph osd pool rm {prev} {prev} --yes-i-really-really-mean-it")
                prev = None
        time.sleep(rnd.uniform(0.5, 3))
    S.succeed(f"ceph osd pool set {name} pg_num 256", f"ceph osd pool set {name} pgp_num 256")
    mgr_start()
    check_crashes(cycle)
    try:
        wait(lambda: up_osds() == len(OSDS) and clean(name), f"{name} clean after the splits", 900, step=5)
    except Exception:
        check_crashes(cycle)
        print(S.succeed(f"ceph -s; ceph health detail; ceph pg ls-by-pool {name} | grep -v 'active+clean' | head -n 40"))
        if not hits:
            raise
    check_crashes(cycle)
    prev = name
    print(f"CYCLE {cycle} done: pool {name} 1 -> 256 PGs, out/in osd.{out_osd}, restarted osd.{restart_osd}, "
          f"split children so far {children}, hits {hits}")

S.succeed("systemctl stop churn")
check_crashes(CYCLES)
print(f"RESULT pg-split-race: {CYCLES} cycles, {children} split children on {len(OSDS)} OSDs, hits {hits}")
assert not hits, f"REPRODUCED: OSD asserts {hits}"
final_checks()
