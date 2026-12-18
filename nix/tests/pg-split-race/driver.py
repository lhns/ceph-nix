# Driver of pg-split-race (appended to osd-cluster/cluster.py): the regression test of patch 0036, the abort
# `OSDShard::register_and_wake_split_child: ceph_assert(p != pg_slots.end())` from `OSD::_finish_splits`, seen once on
# a freshly added OSD while the autoscaler split a new pool from 1 to 129 and then 256 PGs during remapping: a PG
# created by a peering message between OSD::consume_map's priming of split children and its shard map advance missed
# the priming.
# Each cycle creates a pool with one PG and some objects, then raises pg_num_actual and pgp_num_actual in quick steps
# (1 -> 17 -> 129 -> 256; the mgr is stopped meanwhile so that it does not move them back towards the target), while
# one OSD is restarted (PGs loaded from disk), another comes back in just before the split to 256 (PGs instantiated on
# it by peering), snapshots on a side pool add osdmap epochs, and the previous cycle's pool is deleted (PG removal).
# The OSD that comes back in runs with the test hook osd_debug_shard_map_advance_delay (`delay` seconds, 0036), which
# widens the window so that its PG creates land in it, with its in-memory log at debug_osd 20 (all OSDs log level 1,
# where the fix logs, to the file). After `cycles`
# cycles the test fails if any OSD asserted (the in-memory log is dumped with an abort, so a hit shows the create and
# the priming), and with a delay also if the fix never primed a child beyond the shard map (the window was not hit).
import random

CYCLES = P["cycles"]
DELAY = P.get("delay", 0)
STEPS = [17, 129, 256]
rnd = random.Random(P.get("seed", 1))
seen = {}  # osd -> asserts counted so far
hits = []  # (cycle, osd)
children = 0
window = 0  # children primed by 0036 beyond the shard map (its level-1 log line)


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
                f"|_finish_splits|should create|split_pgs|splitting|publish done|delaying the shard map'"
                f" /var/log/ceph/ceph-osd.{o}.log | tail -n 400"))
            S.succeed(f"systemctl is-active ceph-osd-{o} || true")
            osd_restart(o)


def window_hits():
    out = S.succeed("cat /var/log/ceph/ceph-osd.*.log | grep -c 'priming split child' || true")
    return int(out.strip() or 0)


def delay_on(o):
    # debug_osd by tell: ceph.conf's value would win over the mon's config database
    S.succeed(f"ceph config set osd.{o} osd_debug_shard_map_advance_delay {DELAY}",
              f"ceph tell osd.{o} config set debug_osd 1/20")
    wait(lambda: float(S.succeed(f"ceph tell osd.{o} config get osd_debug_shard_map_advance_delay -f json"
                                 " | grep -o '[0-9.]*'")) == DELAY, f"the delay on osd.{o}", 60)


def delay_off(o):
    S.succeed(f"ceph config rm osd.{o} osd_debug_shard_map_advance_delay",
              f"ceph tell osd.{o} config set debug_osd 1/10")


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
    if DELAY:
        delay_on(out_osd)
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
        time.sleep(rnd.uniform(0.5, 3))
        if k == 0:
            osd_restart(restart_osd)
            if prev:
                S.succeed(f"ceph osd pool rm {prev} {prev} --yes-i-really-really-mean-it")
                prev = None
        if k == 1:
            # no pause: the next step's split epoch follows the epoch that brings the OSD back, so its PG creates
            # (129 PGs to place) run while it consumes the split
            S.succeed(f"ceph osd in {out_osd}")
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
    if DELAY:
        delay_off(out_osd)
    window = window_hits()
    prev = name
    print(f"CYCLE {cycle} done: pool {name} 1 -> 256 PGs, out/in osd.{out_osd}, restarted osd.{restart_osd}, "
          f"split children so far {children}, primed in the window so far {window}, hits {hits}")

S.succeed("systemctl stop churn")
check_crashes(CYCLES)
print(f"RESULT pg-split-race: {CYCLES} cycles, {children} split children on {len(OSDS)} OSDs, delay {DELAY} s, "
      f"children primed in the window {window}, hits {hits}")
assert not hits, f"REPRODUCED: OSD asserts {hits}"
assert not DELAY or window, "the delay never put a PG create in the window: the test did not test the race"
final_checks()
