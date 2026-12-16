# Driver of ec-optimized (appended to osd-cluster/cluster.py). An EC 2+2 pool with overwrites and
# `allow_ec_optimizations` (optimized EC, the flag our CephFS archive data pool has): writes, unaligned partial
# overwrites and appends under a self-managed snapshot, CLS calls while every OSD in turn is marked down (interval
# changes under the coroutine path of 21.x, upstream tracker 79515), snapshot removal until its clones are trimmed,
# and a deep scrub of every PG. The content of each object is compared with the bytes written at every step.
W = "/run/pyrados /etc/ec-optimized/workload.py"
POOL = "ecopt"


def workload(*args):
    return S.succeed(f"{W} {' '.join(str(a) for a in args)}").strip()


def pg_states(name=POOL):
    return {k: v["state"] for k, v in pg_stats(name).items()}


S.succeed(
    "ceph osd erasure-code-profile set ec22 k=2 m=2 crush-failure-domain=osd",
    f"ceph osd pool create {POOL} 16 16 erasure ec22",
    f"ceph osd pool set {POOL} allow_ec_overwrites true",
    f"ceph osd pool set {POOL} allow_ec_optimizations true",
    f"ceph osd pool application enable {POOL} rados",
)
p = pool(POOL)
print("pool flags:", p["flags_names"])
assert "ec_optimizations" in p["flags_names"], p["flags_names"]
wait(lambda: clean(POOL), f"{POOL} active+clean", 600)

with subtest("write, snapshot, overwrite: head and snapshot read back"):
    workload("write", 32)
    workload("verify")
    snap = int(workload("snap"))
    workload("overwrite", 7, 16)
    workload("verify")
    workload("verify", snap)
    clones = S.succeed(f"rados -p {POOL} listsnaps obj-0; rados -p {POOL} df")
    print(clones)

with subtest("CLS calls while every OSD in turn is marked down (coroutine path, interval changes)"):
    S.succeed(f"systemd-run --unit=cls-loop {W} cls 150")
    time.sleep(10)
    for o in OSDS:
        S.succeed(f"ceph osd down {o}")
        time.sleep(15)
        wait(lambda: up_osds() == len(OSDS), "all OSDs up again", 300)
    S.wait_until_succeeds("! systemctl is-active cls-loop", timeout=600)
    S.succeed("systemctl show cls-loop -p Result | grep -q success")
    res = json.loads(S.succeed("cat /var/lib/ectest/cls.json"))
    print("cls:", res)
    assert res["counts"]["lock"] > 0 and not res["error_counts"].get("lock"), res
    if P["track"] == "umbrella":
        # 21.x runs CLS ops on optimized EC pools as coroutines; a reading method must work there
        assert res["counts"]["turn_it_to_11"] > 0 and not res["error_counts"].get("turn_it_to_11"), res
        assert res["uppercase"], res
    else:
        # 20.2 has no coroutine path: a CLS method that reads EC data either works or is refused, never half-done
        assert res["uppercase"] in (True, None), res
    wait(lambda: clean(POOL), f"{POOL} active+clean after the OSD downs", 900)
    workload("verify")
    workload("verify", snap)

with subtest("snapshot removed: its clones are trimmed"):
    workload("rmsnap", snap)

    def trimmed():
        states = pg_states()
        if any("snaptrim" in s for s in states.values()):
            return False
        out = S.succeed(f"for i in $(seq 0 31); do rados -p {POOL} listsnaps obj-$i; done")
        return not any(line.split()[0].isdigit() for line in out.splitlines() if line.split())

    wait(trimmed, "the clones of the removed snapshot trimmed", 900)
    workload("verify")

with subtest("deep scrub of every PG: no inconsistency"):
    before = {k: v["last_deep_scrub_stamp"] for k, v in pg_stats(POOL).items()}
    for pg in before:
        S.succeed(f"ceph pg deep-scrub {pg}")

    def scrubbed():
        now = {k: v["last_deep_scrub_stamp"] for k, v in pg_stats(POOL).items()}
        return all(now[k] != before[k] for k in before)

    wait(scrubbed, f"a deep scrub of all {len(before)} PGs", 1800, step=5)
    bad = {k: s for k, s in pg_states().items() if "inconsistent" in s}
    assert not bad, bad
    assert json.loads(S.succeed(f"rados list-inconsistent-pg {POOL}")) == []
    workload("verify")

final_checks()
print("RESULT ec-optimized passed")
