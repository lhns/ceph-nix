# Driver of ec-markdown-dup (appended to osd-cluster/cluster.py): CLS calls on an optimized EC 2+2 pool and the same
# load on a replicated pool while every OSD in turn is marked down, ROUNDS times. Without patch 0061 an OSD that
# processes the map marking it down drops its cluster sessions before its new address is in place, so a peer resends
# its unacked messages into a fresh session: EC sub-writes, their replies and osd_repops arrive twice at the OSD just
# marked down. The primary then aborted in handle_sub_write_reply (map::at), a replica in add_log_entry
# (version <= last_update). Unpatched, 5 of 6 runs of 100 markdowns had a resent session and about 30 % aborted an
# OSD (2026-12-25).
# Fails on any OSD assert or signal, and on any resent message: a new cluster session whose first message does not
# have seq 1 (the messenger logs "missed message? skipped from seq 0 to N" at level 0), which is seen far more often
# than an abort.
W = "/run/pyrados /etc/ec-markdown-dup/workload.py"
ROUNDS = 25  # markdowns per OSD
LOOPS = 6  # CLS loops per pool
WARMUP = 10  # s of load before the first markdown
SETTLE = 3  # s after a markdown, so the OSD has seen the map marking it down before we wait for it to be up
UP_TIMEOUT = 300  # s for all OSDs to be up again
PAUSE = 1  # s between the OSDs being up again and the next markdown
# the messenger's line for a session whose first message is not seq 1
SKIPPED = r"missed message\?  skipped from seq 0 to"

S.succeed(
    "ceph osd erasure-code-profile set ec22 k=2 m=2 crush-failure-domain=osd",
    "ceph osd pool create ecopt 16 16 erasure ec22",
    "ceph osd pool set ecopt allow_ec_overwrites true",
    "ceph osd pool set ecopt allow_ec_optimizations true",
    "ceph osd pool application enable ecopt rados",
    "ceph osd pool create rep 16 16 replicated",
    "ceph osd pool set rep size 3",
    "ceph osd pool set rep min_size 2",
    "ceph osd pool application enable rep rados",
)
wait(lambda: clean("ecopt") and clean("rep"), "ecopt and rep active+clean", 600)
for i in range(LOOPS):
    S.succeed(f"systemd-run --unit=cls-ec-{i} --setenv=POOL=ecopt {W} {i}")
    S.succeed(f"systemd-run --unit=cls-rep-{i} --setenv=POOL=rep {W} {i}")
time.sleep(WARMUP)

crash = []
downs = 0
for downs, o in enumerate((o for _ in range(ROUNDS) for o in OSDS), 1):
    S.succeed(f"ceph osd down {o}")
    time.sleep(SETTLE)
    wait(lambda: up_osds() == len(OSDS) or crashed_osds(), "all OSDs up again (or an OSD abort)", UP_TIMEOUT)
    crash = crashed_osds()
    if crash:
        break
    time.sleep(PAUSE)
    if downs % len(OSDS) == 0:
        print(f"round {downs // len(OSDS)}: no OSD abort ({downs} downs)")

names = [f"cls-{k}-{i}" for i in range(LOOPS) for k in ("ec", "rep")]
units = " ".join(names)
# a loop that died on its own would make a pass vacuous (an OSD crash is reported below instead)
states = out(f"systemctl is-active {units} || true").split()
dead = [n for n, st in zip(names, states) if st != "active"]
if dead and not crash:
    raise Exception(f"workload loop died before the end: {' '.join(dead)}")
S.succeed(f"systemctl stop {units} || true")
# lines as logged (a crash dump repeats them indented, with a "-N>" prefix)
resent = out(f"grep -hE '^[0-9]{{4}}-.*{SKIPPED}' /var/log/ceph/ceph-osd.*.log || true").splitlines()
print(f"{len(resent)} cluster sessions started with a resent message; first ones:", *resent[:10], sep="\n  ")
if crash:
    # an uncaught exception's what() goes to stderr (the journal), not to the OSD log
    print(out(f"grep -m 3 -E 'FAILED (ceph_)?assert|Caught signal' /var/log/ceph/ceph-osd.{crash[0]}.log; "
              f"journalctl -u ceph-osd-{crash[0]} | grep -m 2 -E 'what\\(\\)|terminate' || true"))
    raise Exception(f"osd.{crash[0]} aborted after {downs} markdowns ({len(resent)} resent sessions)")
assert not resent, f"{len(resent)} sessions started with a resent message in {downs} markdowns"
final_checks()
print(f"RESULT ec-markdown-dup passed: {downs} markdowns, no OSD abort, no resent message")
