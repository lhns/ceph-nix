# Driver of ec-write-truncate (appended to osd-cluster/cluster.py). One client op that writes AND truncates to an
# offset that is not stripe-aligned, on an EC 2+2 pool with overwrites and WITHOUT allow_ec_optimizations (the legacy
# EC write path): the write must read-modify-write the stripe, not be taken for an append that zero-fills it. The
# same cases run on a replicated pool as the control (a harness bug shows there too).
W = "/run/pyrados /etc/ec-write-truncate/workload.py"
POOL = "wtec"
CONTROL = "wtrep"

S.succeed(
    "ceph osd erasure-code-profile set ec22 k=2 m=2 crush-failure-domain=osd",
    f"ceph osd pool create {POOL} 16 16 erasure ec22",
    f"ceph osd pool set {POOL} allow_ec_overwrites true",
    f"ceph osd pool application enable {POOL} rados",
    f"ceph osd pool create {CONTROL} 16 16 replicated",
    f"ceph osd pool application enable {CONTROL} rados",
)
print(S.succeed("ceph osd erasure-code-profile get ec22"))
p = pool(POOL)
print("pool flags:", p["flags_names"], "stripe_width:", p["stripe_width"])
assert "ec_optimizations" not in p["flags_names"], p["flags_names"]
assert "ec_overwrites" in p["flags_names"], p["flags_names"]
wait(lambda: clean(POOL) and clean(CONTROL), "both pools active+clean", 600)

with subtest("write and unaligned truncate in one op: replicated control, then EC"):
    rc_rep, out_rep = S.execute(f"{W} {CONTROL} {p['stripe_width']} 2>&1")
    print(out_rep)
    rc_ec, out_ec = S.execute(f"{W} {POOL} {p['stripe_width']} 2>&1")
    print(out_ec)
    assert rc_rep == 0, "the replicated control failed: harness bug"
    assert rc_ec == 0, "EC pool: " + "\n".join(l for l in out_ec.splitlines() if l.startswith(("FAIL", f"{POOL}:")))

final_checks()
print("RESULT ec-write-truncate passed")
