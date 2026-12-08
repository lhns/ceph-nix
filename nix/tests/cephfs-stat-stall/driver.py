# Test script of cephfs-stat-stall.nix (NixOS test driver; `P` holds the parameters from Nix).
# A one-node cluster (mon, memstore OSD, one MDS, no cephx) and two kernel clients on their own VMs. The writer leaves
# dirty pages behind, the reader stats the files. Production's age case: 20 x 1 MB in 2 s, 10 s idle, then readdir and
# stat every file; an unpatched MDS answers the first stats only at its next tick (mds_tick_interval, 5 s).
import json
import re
import statistics
import time

SRV = P["ips"]["server"]
LOAD = P["load"]
D = "/mnt/cephfs/age"
FILES = 20
# of the 20 MB in 20 files; 10 s after the writes the flusher has not yet cleaned all (see mount_clients)
MIN_DIRTY_KB = 10240
MIN_FB_CAPS = 10


def perf():
    j = json.loads(server.succeed("ceph daemon mds.a perf dump"))
    return {"jlat_count": j["mds_log"]["jlat"]["avgcount"], "evadd": j["mds_log"]["evadd"]}


start_all()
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
    "systemd-run --unit=ceph-mds-a ceph-mds -f -i a",
)
server.wait_until_succeeds("ceph mds stat | grep -q up:active", timeout=300)
# The stall is one tick long: a shorter tick would let a regression pass.
tick = float(json.loads(server.succeed("ceph daemon mds.a config get mds_tick_interval"))["mds_tick_interval"])
assert tick == 5, tick

for m in (writer, reader):
    m.succeed("modprobe ceph")
    m.succeed("mkdir -p /mnt/cephfs", f"mount -t ceph {SRV}:6789:/ /mnt/cephfs -o name=admin")
# A new mount's bdi has almost no share of the background dirty threshold, so the flusher writes its pages back
# within ~5 s. Production's long-lived mount keeps them for up to dirty_expire (30 s); a guaranteed share restores that
# without touching the expire/writeback sysctls.
writer.succeed("for b in /sys/class/bdi/ceph-*; do echo 50 > $b/min_ratio; done")
sessions = json.loads(server.succeed("ceph daemon mds.a session ls"))
assert len({s["id"] for s in sessions}) == 2, sessions  # two independent kernel clients

writer.succeed(f"mkdir -p {D}")
reader.succeed(f"ls {D}")
writer.succeed(f"python3 {LOAD} write {D} {FILES} 1048576 30 2")
time.sleep(10)
dirty = writer.succeed("grep -E '^(Dirty|Writeback):' /proc/meminfo")
caps = writer.succeed("cat /sys/kernel/debug/ceph/*/caps 2>&1 || true")
# Precondition: the writer still holds dirty pages and Fb (buffer) caps; otherwise the stats cannot stall and a pass
# would prove nothing.
dirty_kb = int(re.search(r"^Dirty:\s+(\d+) kB", dirty, re.M).group(1))
fb_caps = len(re.findall(r"^0x\S+\s+\d+\s+\S*F[sxcrwbal]*b", caps, re.M))
assert dirty_kb >= MIN_DIRTY_KB, f"writer has only {dirty_kb} kB dirty before the stats: {dirty!r}"
assert fb_caps >= MIN_FB_CAPS, f"writer holds Fb on {fb_caps} files before the stats: {caps!r}"

p0 = perf()
durs = json.loads(reader.succeed(f"python3 {LOAD} listat {D}"))
p1 = perf()
assert len(durs) == FILES, durs
worst = max(durs)
print(
    f"RESULT age: n={len(durs)} median={statistics.median(durs):.3f} max={worst:.3f} sum={sum(durs):.3f} "
    f"dirty={dirty_kb} kB Fb caps={fb_caps} journal flushes={p1['jlat_count'] - p0['jlat_count']} "
    f"events={p1['evadd'] - p0['evadd']}"
)

if P["stallThreshold"] is not None:
    assert worst < P["stallThreshold"], f"worst stat {worst:.3f} s >= {P['stallThreshold']} s"
