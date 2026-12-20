# Driver of crc32c-no-pclmul (appended to osd-cluster/cluster.py). The VM's CPU is qemu's default model (qemu64,
# "QEMU Virtual CPU version 2.5+") plus SSE 4.2, AVX2 and AES, as a Proxmox VE guest may have it: no PCLMULQDQ.
# 21.2.0's crc32c dispatch picks its SSE 4.2 code without PCLMUL there, which reads past short buffers, and the mon,
# the mgr and every client segfaulted at their first messenger frames (patch 0038); so without the fix the bootstrap
# above already fails (the CLI's `mon stat` never answers). Then: crc32c through the dispatch on every alignment, a
# replicated pool written and read back with sizes that end at every offset, and no daemon crashed.
POOL = "rep"

with subtest("the CPU model has SSE 4.2 but neither PCLMULQDQ nor AVX-512"):
    cpu_flags = set(S.succeed("grep -m1 '^flags' /proc/cpuinfo").split(":", 1)[1].split())
    print("guest CPU flags:", " ".join(sorted(cpu_flags)))
    assert "sse4_2" in cpu_flags, "no sse4_2: the test would not reach the SSE 4.2 crc32c"
    assert "pclmulqdq" not in cpu_flags and "avx512f" not in cpu_flags, "the CPU model must lack PCLMULQDQ and AVX-512"

with subtest("crc32c through the CPU dispatch: every alignment of short buffers, long ones, the check value"):
    print(S.succeed("/run/pyrados /etc/crc32c-no-pclmul/crc32c.py"))

with subtest("write and read back objects whose sizes end at every offset"):
    S.succeed(
        f"ceph osd pool create {POOL} 8 8",
        f"ceph osd pool application enable {POOL} rados",
    )
    wait(lambda: clean(POOL), f"{POOL} active+clean", 600)
    sizes = [1, 2, 3, 5, 7, 13, 4096 + 3, 65536 + 5, 1048576 + 7, 4194304]
    S.succeed("mkdir -p /tmp/objs")
    for n in sizes:
        S.succeed(
            f"head -c {n} /dev/urandom > /tmp/objs/{n}",
            f"rados -p {POOL} put obj-{n} /tmp/objs/{n}",
        )
    for n in sizes:
        S.succeed(f"rados -p {POOL} get obj-{n} /tmp/objs/{n}.out", f"cmp /tmp/objs/{n} /tmp/objs/{n}.out")
    print(S.succeed(f"rados -p {POOL} df; ceph health detail"))

with subtest("no daemon crashed"):
    final_checks()
    S.fail("grep -lE 'Caught signal|FAILED (ceph_)?assert' /var/log/ceph/ceph-mon.*.log /var/log/ceph/ceph-mgr.*.log")
