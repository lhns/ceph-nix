# Driver of mgr-mapcache-leak (appended to osd-cluster/cluster.py). 21.2.0's MgrMapCache<PyObject*> frees erased and
# replaced entries with Py_AddPendingCall(), which never runs in ceph-mgr, so every cache entry that a pg or osd map
# change invalidates leaks (patch 0040): the prometheus module's collection thread reads get('pg_dump') etc. every
# scrape_interval and the active mgr grows by the size of the dumps each time. Tentacle's old cache (off by default)
# is the control. A write loop keeps the pg stats changing; the mgr's VmRSS is sampled after a warm-up and its slope
# must stay under THRESHOLD_MB_PER_MIN.
POOL = "rep"
PGS = 256
SCRAPE_INTERVAL = 5
WARMUP = 90  # s of load before sampling (module start, caches and allocator settle)
SAMPLES = 24
SAMPLE_STEP = 15  # s; 6 minutes of samples
THRESHOLD_MB_PER_MIN = 8  # measured in CI: unfixed Umbrella 31.5, Tentacle (control) 1.3

with subtest("the map cache is on (Umbrella) and prometheus collects quickly"):
    if P["track"] == "umbrella":
        enabled = S.succeed("ceph config get mgr mgr_map_cache_enabled").strip()
        assert enabled == "true", f"mgr_map_cache_enabled is {enabled!r}: the test would not exercise the cache"
    S.succeed(
        f"ceph config set mgr mgr/prometheus/scrape_interval {SCRAPE_INTERVAL}",
        "ceph mgr module enable prometheus",
    )
    wait(lambda: "prometheus" in j("ceph mgr services"), "the prometheus endpoint", 300)

with subtest("a pool with many PGs, clean"):
    S.succeed(
        f"ceph osd pool create {POOL} {PGS} {PGS}",
        f"ceph osd pool application enable {POOL} rados",
    )
    wait(lambda: clean(POOL), f"{POOL} active+clean", 900)
    wait(lambda: int(S.succeed("curl -s localhost:9283/metrics | grep -c '^ceph_pg_'").strip() or 0) > 0,
         "prometheus metrics", 120)

with subtest("writes keep the PG stats changing"):
    S.succeed(
        "printf 'i=0; while true; do rados -p %s put o$((i %% 200)) /etc/hostname; i=$((i+1)); sleep 0.2; done\\n' "
        f"{POOL} > /run/writer.sh",
        "systemd-run --unit=writer --property=Restart=no sh /run/writer.sh",
    )


def mgr_rss_kb():
    pid = S.succeed("systemctl show -p MainPID --value ceph-mgr-x").strip()
    assert pid and pid != "0", "no mgr pid"
    return int(S.succeed(f"awk '/^VmRSS:/ {{print $2}}' /proc/{pid}/status").strip())


with subtest("the active mgr's memory does not grow"):
    pid = S.succeed("systemctl show -p MainPID --value ceph-mgr-x").strip()
    print("mgr:", S.succeed(f"cat /proc/{pid}/comm; tr '\\0' ' ' < /proc/{pid}/cmdline"))
    time.sleep(WARMUP)
    series = []
    for _ in range(SAMPLES):
        series.append((time.time(), mgr_rss_kb()))
        time.sleep(SAMPLE_STEP)
    t0 = series[0][0]
    xs = [(t - t0) / 60 for t, _ in series]  # min
    ys = [kb / 1024 for _, kb in series]  # MB
    mx, my = sum(xs) / len(xs), sum(ys) / len(ys)
    slope = sum((x - mx) * (y - my) for x, y in zip(xs, ys)) / sum((x - mx) ** 2 for x in xs)
    print("mgr VmRSS MB:", " ".join(f"{y:.1f}" for y in ys))
    print(f"MGR RSS SLOPE {P['track']}: {slope:.2f} MB/min (threshold {THRESHOLD_MB_PER_MIN}), "
          f"{ys[-1] - ys[0]:.1f} MB over {xs[-1]:.1f} min")
    assert slope < THRESHOLD_MB_PER_MIN, f"the mgr grows by {slope:.2f} MB/min: cache entries leak"

with subtest("no daemon crashed"):
    S.succeed("systemctl stop writer || true")
    final_checks()
    S.fail("grep -lE 'Caught signal|FAILED (ceph_)?assert' /var/log/ceph/ceph-mon.*.log /var/log/ceph/ceph-mgr.*.log")
