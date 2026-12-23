# Test script of mds-trim-throttle.nix (NixOS test driver; `P` holds the parameters from Nix).
# One-node cluster with an MDS whose mds_cache_trim_threshold is 64. A client creates and stats FILES files and drops its
# own caches (so the MDS holds only unreferenced dentries), then `cache drop` makes the MDS trim far more than the
# threshold in one burst: trim_lru() hits the throttle. Unpatched 21.2.0 aborts on PerfCounters::inc there.
import json

SRV = P["ips"]["server"]
D = "/mnt/cephfs/trim"
FILES = 3000
CRASH_DIR = "/var/lib/ceph/crash"

start_all()
for m in (server, client):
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
    "systemd-run --unit=ceph-mds-a ceph-mds -f -i a",
)
server.wait_until_succeeds("ceph mds stat | grep -q up:active", timeout=300)


def mds_conf(name):
    return json.loads(server.succeed(f"ceph daemon mds.a config get {name}"))[name]


# The test is vacuous with other values: the threshold must be small against the dentries that one trim expires.
assert mds_conf("mds_cache_trim_threshold") == "64", mds_conf("mds_cache_trim_threshold")
assert mds_conf("mds_cache_memory_limit") == "134217728", mds_conf("mds_cache_memory_limit")


def throttle_count():
    return json.loads(server.succeed("ceph daemon mds.a perf dump mds_cache"))["mds_cache"]["cache_trim_throttle"]


client.succeed("modprobe ceph")
client.succeed("mkdir -p /mnt/cephfs", f"mount -t ceph {SRV}:6789:/ /mnt/cephfs -o name=admin")

with subtest("create and stat the files"):
    client.succeed(f"mkdir -p {D}")
    client.succeed(f"cd {D} && seq 1 {FILES} | xargs touch")
    n = int(client.succeed(f"ls -l {D} | wc -l")) - 1
    assert n == FILES, n
    # the client lets go of its dentries and caps, so the MDS can expire all of them
    client.succeed("sync; echo 3 > /proc/sys/vm/drop_caches")
    inodes = json.loads(server.succeed("ceph daemon mds.a perf dump mds_mem"))["mds_mem"]["ino"]
    assert inodes >= FILES, f"the MDS caches only {inodes} inodes"

with subtest("cache drop trims past the threshold"):
    # journaled dentries are dirty and cannot be expired; flush them first
    server.succeed("ceph tell mds.a flush journal")
    for _ in range(3):
        # an aborted MDS makes the command fail or time out; the checks below name the cause
        server.execute("ceph tell mds.a cache drop 30")
        if server.execute("systemctl is-active ceph-mds-a")[0] != 0 or throttle_count() > 0:
            break

with subtest("the MDS survived"):
    status, out = server.execute("systemctl is-active ceph-mds-a")
    assert status == 0, f"ceph-mds-a is {out.strip()!r} after cache drop (aborted?)"
    crashes = server.succeed(f"ls {CRASH_DIR} 2>/dev/null || true").strip()
    assert not crashes, f"crash dumps in {CRASH_DIR}: {crashes!r}"
    server.succeed("ceph mds stat | grep -q up:active")

with subtest("the throttle path ran"):
    count = throttle_count()
    print(f"RESULT cache_trim_throttle={count} inodes={inodes}")
    assert count > 0, "cache_trim_throttle is 0: trim_lru() never hit the throttle, the test proved nothing"
