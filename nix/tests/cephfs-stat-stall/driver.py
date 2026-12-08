# Test script of cephfs-stat-stall.nix (NixOS test driver; `P` holds the parameters from Nix).
# A one-node cluster (mon, memstore OSD, one MDS, no cephx) and two kernel clients on their own VMs. The writer leaves
# dirty pages behind, the reader stats the files; per workload: each stat's latency and the MDS counter deltas.
# The MDS runs with debug_mds/debug_journaler 10; its log is in $out/server-logs.
import json
import os
import re
import statistics
import time

SRV = P["ips"]["server"]
LOAD = P["load"]
results = {"params": P, "phases": []}
# of the age workload's 20 MB in 20 files
MIN_DIRTY_KB = 10240
MIN_FB_CAPS = 10


def perf():
    j = json.loads(server.succeed("ceph daemon mds.a perf dump"))
    return {
        "jlat_count": j["mds_log"]["jlat"]["avgcount"],
        "jlat_sum": j["mds_log"]["jlat"]["sum"],
        "evadd": j["mds_log"]["evadd"],
        "revoke": j["mds"]["ceph_cap_op_revoke"],
        "caps": j["mds"]["handle_client_caps"],
        "caps_dirty": j["mds"]["handle_client_caps_dirty"],
    }


def now(m):
    return float(m.succeed("date +%s.%N"))


def summary(durs):
    s = sorted(durs)
    return {
        "n": len(s),
        "median": statistics.median(s),
        "p90": s[min(len(s) - 1, int(round(0.9 * (len(s) - 1))))],
        "max": s[-1],
        "sum": sum(s),
        "over_0.5s": sum(d > 0.5 for d in s),
    }


def mount_clients():
    for m in (writer, reader):
        m.succeed("mkdir -p /mnt/cephfs", f"mount -t ceph {SRV}:6789:/ /mnt/cephfs -o name=admin")
    # A new mount's bdi has almost no share of the background dirty threshold, so the flusher writes its pages back
    # within ~5 s (seen in the first run: Dirty 0 kB after 10 s). Production's long-lived mount keeps them for up to
    # dirty_expire (30 s); a guaranteed share restores that without touching the expire/writeback sysctls.
    writer.succeed("for b in /sys/class/bdi/ceph-*; do echo 50 > $b/min_ratio; done")


def umount_clients():
    for m in (writer, reader):
        m.succeed("umount /mnt/cephfs")


def start_mds(tick):
    server.succeed(f"systemd-run --unit=ceph-mds-tick{tick} ceph-mds -f -i a --mds_tick_interval={tick}")
    server.wait_until_succeeds("ceph mds stat | grep -q up:active", timeout=300)
    got = json.loads(server.succeed("ceph daemon mds.a config get mds_tick_interval"))["mds_tick_interval"]
    assert float(got) == float(tick), got


def stop_mds(tick):
    server.succeed(f"systemctl stop ceph-mds-tick{tick}", "ceph mds fail a")
    server.wait_until_succeeds("! ceph mds stat | grep -q up:active", timeout=120)


def run(tag, tick, fn):
    """Runs one workload, records timings, counters and the server-clock window (for the MDS log)."""
    p0, t0 = perf(), now(server)
    data = fn(f"/mnt/cephfs/{tag}")
    p1, t1 = perf(), now(server)
    durs = [r["dur"] for r in data["stats"]]
    ph = {
        "tag": tag,
        "tick": tick,
        "server_window": [t0, t1],
        "summary": summary(durs),
        "perf_delta": {k: p1[k] - p0[k] for k in p0},
        **data,
    }
    results["phases"].append(ph)
    s = ph["summary"]
    print(
        f"RESULT {tag}: n={s['n']} median={s['median']:.3f} p90={s['p90']:.3f} max={s['max']:.3f} "
        f"over_0.5s={s['over_0.5s']} perf_delta={ph['perf_delta']}"
    )
    return ph


def rename_rounds(d):
    """ceph/ceph#74245's reproducer: the writer replaces a file by rename, the other client stats it."""
    writer.succeed(f"mkdir -p {d}")
    reader.succeed(f"ls {d}")
    stats = []
    for i in range(P["rounds"]):
        writer.succeed(f"echo 'round {i}' > {d}/t{i}.tmp && mv {d}/t{i}.tmp {d}/f{i}")
        stats += json.loads(reader.succeed(f"python3 {LOAD} stat {d}/f{i}"))
        time.sleep(1)
    return {"stats": stats}


def age(d):
    """Production benchmark's age case: 20 x 1 MB in 2 s, 10 s idle, then readdir and stat every file."""
    writer.succeed(f"mkdir -p {d}")
    reader.succeed(f"ls {d}")
    unit = "dirty-" + os.path.basename(d)
    writer.succeed(f"systemd-run --unit={unit} python3 {LOAD} sample-dirty /tmp/{unit}.txt 30")
    writes = json.loads(writer.succeed(f"python3 {LOAD} write {d} 20 1048576 30 2"))
    time.sleep(10)
    dirty = writer.succeed("grep -E '^(Dirty|Writeback):' /proc/meminfo")
    caps = writer.succeed("cat /sys/kernel/debug/ceph/*/caps 2>&1 || true")
    # Precondition: the writer still holds dirty pages and Fb (buffer) caps; otherwise the stats cannot stall and a
    # pass would prove nothing.
    dirty_kb = int(re.search(r"^Dirty:\s+(\d+) kB", dirty, re.M).group(1))
    fb_caps = len(re.findall(r"^0x\S+\s+\d+\s+\S*F[sxcrwbal]*b", caps, re.M))
    assert dirty_kb >= MIN_DIRTY_KB, f"writer has only {dirty_kb} kB dirty before the stats: {dirty!r}"
    assert fb_caps >= MIN_FB_CAPS, f"writer holds Fb on {fb_caps} files before the stats: {caps!r}"
    stats = json.loads(reader.succeed(f"python3 {LOAD} listat {d}"))
    writer.succeed(f"systemctl stop {unit} || true")
    return {
        "stats": stats,
        "writes": writes,
        "writer_meminfo_before_stats": dirty,
        "writer_caps_before_stats": caps,
        "writer_dirty_samples": writer.succeed(f"cat /tmp/{unit}.txt"),
    }


start_all()
try:
    for m in (server, writer, reader):
        m.wait_for_unit("multi-user.target")

    server.succeed(
        "mkdir -p /var/lib/ceph/mon/ceph-a /var/lib/ceph/osd/ceph-0 /var/lib/ceph/mds/ceph-a /var/log/ceph /run/ceph",
        "ceph-authtool --create-keyring /tmp/mon.keyring --gen-key -n mon. --cap mon 'allow *'",
        f"monmaptool --create --addv a '[v2:{SRV}:3300,v1:{SRV}:6789]' --fsid {P['fsid']} /tmp/monmap",
        "ceph-mon --mkfs -i a --monmap /tmp/monmap --keyring /tmp/mon.keyring",
        "systemd-run --unit=ceph-mon-a ceph-mon -f -i a",
    )
    server.wait_until_succeeds("ceph --connect-timeout 10 mon stat", timeout=180)
    server.succeed(
        f"ceph osd new {P['osdUuid']}",
        f"ceph-osd -i 0 --mkfs --osd-uuid {P['osdUuid']}",
        "systemd-run --unit=ceph-osd-0 ceph-osd -f -i 0",
    )
    server.wait_until_succeeds("ceph osd stat | grep -q '1 up'", timeout=300)
    server.succeed(
        "ceph osd pool create cephfs_metadata 8",
        "ceph osd pool create cephfs_data 16",
        "ceph fs new cephfs cephfs_metadata cephfs_data",
    )
    results["ceph_version"] = server.succeed("ceph-mds --version").strip()

    for m in (writer, reader):
        m.succeed("modprobe ceph")
    results["writer_kernel"] = writer.succeed("uname -r").strip()
    results["writer_sysctl"] = writer.succeed("sysctl vm.dirty_expire_centisecs vm.dirty_writeback_centisecs")
    results["clock_offsets"] = {}

    for n, tick in enumerate(P["ticks"]):
        if n:
            stop_mds(P["ticks"][n - 1])
        start_mds(tick)
        mount_clients()
        sessions = json.loads(server.succeed("ceph daemon mds.a session ls"))
        ids = sorted({s["id"] for s in sessions})
        assert len(ids) == 2, sessions  # two independent kernel clients
        results.setdefault("sessions", {})[str(tick)] = [
            {"id": s["id"], "host": s.get("client_metadata", {}).get("hostname")} for s in sessions
        ]
        results["clock_offsets"][str(tick)] = {m.name: now(m) - now(server) for m in (writer, reader)}
        run(f"rename-t{tick}", tick, rename_rounds)
        run(f"age-t{tick}", tick, age)
        umount_clients()

    results["worst_age_at_default_tick"] = next(
        p["summary"]["max"] for p in results["phases"] if p["tag"] == f"age-t{P['ticks'][0]}"
    )
finally:
    for m in (server, writer, reader):
        m.execute("dmesg > /tmp/dmesg.txt; journalctl -b --no-pager > /tmp/journal.txt")
        m.copy_from_vm("/tmp/dmesg.txt", f"{m.name}-logs")
        m.copy_from_vm("/tmp/journal.txt", f"{m.name}-logs")
    server.execute("cp -r /var/log/ceph /tmp/ceph-logs")
    server.copy_from_vm("/tmp/ceph-logs", "server-logs")
    with open(os.path.join(server.out_dir, "results.json"), "w") as f:
        json.dump(results, f, indent=1)

if P["stallThreshold"] is not None:
    worst = results["worst_age_at_default_tick"]
    assert worst < P["stallThreshold"], f"worst age stat at the default tick {worst:.3f} s >= {P['stallThreshold']} s"
