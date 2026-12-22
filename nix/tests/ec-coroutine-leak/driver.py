# Driver of ec-coroutine-leak (appended to osd-cluster/cluster.py). 21.2.0 runs a MOSDOp with a CEPH_OSD_OP_CALL on a
# pool with allow_ec_optimizations as a boost coroutine with a 128 KiB stack; an op that finishes without yielding
# (a CALL on a missing object ends with ENOENT, a method that does not read EC data) dropped the last reference to its
# coroutine from inside it, so the stack was never freed (upstream tracker 81777, patch 0031). The in-use bytes of
# every OSD's tcmalloc (`heap stats`) must not grow with the number of CALLs. The same loop on an EC pool without
# the flag is the control. Umbrella only: 20.2 has no coroutine path.
import re

W = "/run/pyrados /etc/ec-coroutine-leak/workload.py"
N_MISSING = 20000  # unfixed: 20000 x 128 KiB = 2.5 GiB over the OSDs
N_EXISTING = 10000
N_CONTROL = 10000
WARMUP = 500
THRESHOLD_MB = 64  # in total, over all OSDs
STACK = 128 * 1024


def in_use():
    """Bytes in use by the application, per OSD (tcmalloc `heap stats`)."""
    out = {}
    for o in OSDS:
        txt = S.succeed(f"ceph tell osd.{o} heap stats 2>&1")
        m = re.search(r"MALLOC:\s+(\d+)\s+\(.*?\)\s+Bytes in use by application", txt)
        assert m, f"no tcmalloc heap stats from osd.{o}: {txt!r}"
        out[o] = int(m.group(1))
    return out


def loop(pool_name, kind, n):
    S.succeed(f"{W} {pool_name} {kind} {WARMUP}")
    before = in_use()
    t0 = time.time()
    res = json.loads(S.succeed(f"{W} {pool_name} {kind} {n}"))
    secs = time.time() - t0
    after = in_use()
    grown = sum(after[o] - before[o] for o in OSDS)
    per_op = grown / n
    print(f"RESULT {pool_name} {kind}: {n} calls in {secs:.0f} s, results {res}, in-use growth {grown / 2**20:.1f} MiB "
          f"= {per_op:.0f} B/op ({per_op / STACK:.2f} stacks of 128 KiB); per OSD "
          f"{ {o: round((after[o] - before[o]) / 2**20, 1) for o in OSDS} } MiB")
    return grown, per_op, res


S.succeed(
    "ceph osd erasure-code-profile set ec22 k=2 m=2 crush-failure-domain=osd",
    "ceph osd pool create ecopt 16 16 erasure ec22",
    "ceph osd pool create ecplain 16 16 erasure ec22",
)
for name in ("ecopt", "ecplain"):
    S.succeed(f"ceph osd pool set {name} allow_ec_overwrites true", f"ceph osd pool application enable {name} rados")
S.succeed("ceph osd pool set ecopt allow_ec_optimizations true")
assert "ec_optimizations" in pool("ecopt")["flags_names"]
assert "ec_optimizations" not in pool("ecplain")["flags_names"]
for name in ("ecopt", "ecplain"):
    wait(lambda: clean(name), f"{name} active+clean", 600)

# all three loops run and report their bytes per op before any assertion, so a failing run still shows each number
runs = {}
with subtest("control: CALLs on a missing object, EC pool without optimizations"):
    runs["control"] = (N_CONTROL, "ENOENT", *loop("ecplain", "missing", N_CONTROL))
with subtest("CALLs on a missing object, optimized EC pool: the coroutine ends without yielding"):
    runs["missing"] = (N_MISSING, "ENOENT", *loop("ecopt", "missing", N_MISSING))
with subtest("CALLs on an existing object, optimized EC pool"):
    runs["existing"] = (N_EXISTING, "ok", *loop("ecopt", "existing", N_EXISTING))

with subtest("the heap does not grow with the number of CALLs"):
    bad = []
    for name, (n, want, grown, per_op, res) in runs.items():
        assert res.get(want, 0) > 0.99 * n, (name, res)
        if grown >= THRESHOLD_MB * 2**20:
            bad.append(f"{name}: {grown / 2**20:.1f} MiB in use more after {n} CALLs ({per_op:.0f} B/op)")
    assert not bad, "coroutine stacks leak: " + "; ".join(bad)

final_checks()
print("RESULT ec-coroutine-leak passed")
