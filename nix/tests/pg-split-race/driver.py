# Driver of pg-split-race (appended to osd-cluster/cluster.py), the regression test of patch 0036: a PG created by a
# peering message between OSD::consume_map's priming of split children and its shard map advance missed the priming,
# and its split aborted the OSD in register_and_wake_split_child (seen once on a freshly added OSD while the
# autoscaler split a new pool).
# Split cycles: a 1-PG pool with objects goes 1 -> 17 -> 129 -> 256 by pg_num_actual/pgp_num_actual (mgr stopped),
# while one OSD is restarted, another comes back in right before the split to 256, snapshots on a side pool add
# epochs and the previous pool is deleted. Merge cycles: a 64-PG pool with objects goes to 8 by the mgr while the
# delayed OSD is marked in and out. The OSD coming in runs with the hook osd_debug_shard_map_advance_delay (`delay`
# seconds; it exists only in the `-split-hook` Ceph build, shard-map-advance-delay.patch, ADR 0022) and its in-memory
# log at 20 (dumped with an abort); 0036's line ("priming split child") is at level 1.
# Fails on any OSD assert; on a liveness failure after a cycle (pool not clean in time, blocked ops on the delayed
# OSD, slow ops, objects not read back: a primed slot whose split never comes parks its ops); and, with a delay, if
# the fix never primed a child in the window. Merge cycles report the creates of their pool's PGs inside a window.
import random

CYCLES = P["cycles"]
MERGE_CYCLES = P.get("merge_cycles", 0)
DELAY = P.get("delay", 0)
STEPS = [17, 129, 256]
rnd = random.Random(P.get("seed", 1))
seen = {}  # osd -> asserts counted so far
hits = []  # (cycle, osd)
children = 0
window = 0  # children primed by 0036 beyond the shard map (its level-1 log line)
stuck = []  # (cycle, what) liveness failures
merge_window_creates = 0  # creates of a merge pool's PGs on the delayed OSD inside a delay window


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
                f"grep -nE 'FAILED (ceph_)?assert|register_and_wake_split_child|priming|unprime"
                f"|_finish_splits|should create|split_pgs|splitting|publish done|delaying the shard map'"
                f" /var/log/ceph/ceph-osd.{o}.log | tail -n 400"))
            S.succeed(f"systemctl is-active ceph-osd-{o} || true")
            osd_restart(o)


def window_hits():
    out = S.succeed("cat /var/log/ceph/ceph-osd.*.log | grep -c 'priming split child' || true")
    return int(out.strip() or 0)


def delay_on(o, level="1/20"):
    # debug_osd by tell: ceph.conf's value would win over the mon's config database
    S.succeed(f"ceph config set osd.{o} osd_debug_shard_map_advance_delay {DELAY}",
              f"ceph tell osd.{o} config set debug_osd {level}")
    wait(lambda: float(S.succeed(f"ceph tell osd.{o} config get osd_debug_shard_map_advance_delay -f json"
                                 " | grep -o '[0-9.]*'")) == DELAY, f"the delay on osd.{o}", 60)


def delay_off(o):
    S.succeed(f"ceph config rm osd.{o} osd_debug_shard_map_advance_delay",
              f"ceph tell osd.{o} config set debug_osd 1/10")


def liveness(cycle, name, o):
    """Record (not raise) a liveness failure: no blocked ops on the delayed OSD, no slow ops, objects read back."""
    blocked = j(f"ceph tell osd.{o} dump_blocked_ops").get("num_blocked_ops", 0)
    if blocked:
        stuck.append((cycle, f"osd.{o} {blocked} blocked ops"))
        print(S.succeed(f"ceph tell osd.{o} dump_blocked_ops | head -c 4000"))
    if S.execute("ceph health detail | grep -q SLOW_OPS")[0] == 0:
        stuck.append((cycle, "SLOW_OPS"))
        print(S.succeed("ceph health detail"))
    rc, out = S.execute(
        f"timeout 180 bash -c 'head -c 65536 /dev/urandom > /tmp/lv; for i in $(seq 64); do "
        f"rados -p {name} put lv$i /tmp/lv && rados -p {name} get lv$i /tmp/lv.out && cmp -s /tmp/lv /tmp/lv.out "
        f"|| {{ echo lv$i; exit 1; }}; done'")
    if rc:
        stuck.append((cycle, f"write/read on {name} failed: {out.strip()}"))


def wait_clean(cycle, name, what, timeout, pred=None):
    try:
        wait(lambda: up_osds() == len(OSDS) and (pred is None or pred()) and clean(name), what, timeout, step=5)
        return True
    except Exception:
        check_crashes(cycle)
        print(S.succeed("ceph -s; ceph health detail; "
                        f"ceph pg ls-by-pool {name} | grep -v 'active+clean' | head -n 40"))
        stuck.append((cycle, f"not {what} within {timeout} s"))
        return False


def window_creates(o, since_line, pool_id):
    """Creates of pool `pool_id`'s PGs logged by osd.o after line `since_line` within DELAY s after a delay start."""
    out = S.succeed(
        f"tail -n +{since_line} /var/log/ceph/ceph-osd.{o}.log | grep -aE "
        f"'delaying the shard map advance|_process {pool_id}\\.[0-9a-f]+ no pg, should create' | cut -c1-200 || true")
    n, start = 0, None
    for line in out.splitlines():
        try:
            t = time.mktime(time.strptime(line[:19], "%Y-%m-%dT%H:%M:%S")) + float("0" + line[19:23])
        except ValueError:
            continue
        if "delaying the shard map advance" in line:
            start = t
        elif start is not None and t - start <= DELAY:
            n += 1
    return n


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
    if wait_clean(cycle, name, f"{name} clean after the splits", 900):
        liveness(cycle, name, out_osd)
    check_crashes(cycle)
    if DELAY:
        delay_off(out_osd)
    window = window_hits()
    prev = name
    print(f"CYCLE {cycle} done: pool {name} 1 -> 256 PGs, out/in osd.{out_osd}, restarted osd.{restart_osd}, "
          f"split children so far {children}, primed in the window so far {window}, hits {hits}")

if prev:
    S.succeed(f"ceph osd pool rm {prev} {prev} --yes-i-really-really-mean-it")
for m in range(MERGE_CYCLES):
    cycle = CYCLES + m
    name = f"merge{m}"
    x = rnd.choice(OSDS)
    S.succeed(f"ceph osd out {x}")
    if DELAY:
        delay_on(x, "20/20")
    S.succeed(f"ceph osd pool create {name} 64 64 >/dev/null", f"ceph osd pool application enable {name} rados")
    wait_clean(cycle, name, f"{name} clean", 600)
    pool_id = pool(name)["pool"]
    since = int(S.succeed(f"wc -l < /var/log/ceph/ceph-osd.{x}.log").strip()) + 1
    S.succeed(f"rados -p {name} bench 5 write -b 4096 -t 16 --no-cleanup >/dev/null")
    S.succeed(f"ceph osd pool set {name} pg_num 8")
    # in and out while the mgr merges: the delayed OSD's PG creates by peering meet the merge epochs
    for _ in range(3):
        time.sleep(rnd.uniform(2, 6))
        S.succeed(f"ceph osd in {x}")
        time.sleep(rnd.uniform(2, 6))
        S.succeed(f"ceph osd out {x}")
    S.succeed(f"ceph osd in {x}")
    check_crashes(cycle)
    if wait_clean(cycle, name, f"{name} merged to 8 and clean", 1800,
                  pred=lambda: (lambda p: p["pg_num"] == 8 and p["pg_placement_num"] == 8)(pool(name))):
        liveness(cycle, name, x)
    check_crashes(cycle)
    if DELAY:
        merge_window_creates += window_creates(x, since, pool_id)
        delay_off(x)
    S.succeed(f"ceph osd pool rm {name} {name} --yes-i-really-really-mean-it")
    print(f"MERGE CYCLE {m} done: pool {name} 64 -> 8 PGs, delayed osd.{x} in/out, creates of its PGs in a window "
          f"so far {merge_window_creates}, hits {hits}, liveness failures {stuck}")

S.succeed("systemctl stop churn")
check_crashes(CYCLES + MERGE_CYCLES)
print(f"RESULT pg-split-race: {CYCLES} split cycles, {children} split children on {len(OSDS)} OSDs, delay {DELAY} s, "
      f"children primed in the window {window}; {MERGE_CYCLES} merge cycles, merge-pool creates in a window "
      f"{merge_window_creates}; hits {hits}; liveness failures {stuck}")
assert not hits, f"REPRODUCED: OSD asserts {hits}"
assert not stuck, f"liveness failures: {stuck}"
assert not DELAY or window, "the delay never put a PG create in the window: the test did not test the race"
final_checks()
