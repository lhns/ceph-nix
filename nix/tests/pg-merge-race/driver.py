# Test script of pg-merge-race.nix (NixOS test driver; `P` holds the parameters from Nix).
# A one-node cluster: mon, bare mgr, four memstore OSDs, no cephx, size-2 pools. See the .nix file for the cases.
# Pool states come from the mgr (`ceph pg ls-by-pool`, up to one stats period old); pg_num and pg_num_pending from the
# mon (`ceph osd dump`). Every pass is backed by a log line or a state that shows the case was exercised.
import datetime
import json
import re
import time
import uuid

FIXED = P["expect"] == "fixed"
assert P["expect"] in ("fixed", "race"), P["expect"]
CASES = P["cases"] or (["1", "2", "3", "4", "4b", "5"] if FIXED else ["1", "3", "4"])
OSDS = list(range(P["osds"]))
CHURN_LOOPS = 2 if P["track"] == "umbrella" else 1
S = server  # noqa: F821 (the test driver defines the node)


def j(cmd):
    # the CLI's stdout is JSON; once in a long poll it came back garbled (two lines, cut off): read it again
    for attempt in range(5):
        out = S.succeed(cmd + " -f json 2>/dev/null")
        try:
            return json.loads(out)
        except ValueError:
            print(f"unparsable output of {cmd!r} (attempt {attempt + 1}): {out[:200]!r}")
            time.sleep(1)
    raise Exception(f"no JSON from {cmd!r}")


def dump():
    return j("ceph osd dump")


def pool(name, d=None):
    return next(p for p in (d or dump())["pools"] if p["pool_name"] == name)


def pgid(name, ps):
    return f"{pool(name)['pool']}.{ps:x}"


def parent(ps):
    # pg_t::get_parent(): clear the highest set bit
    return ps & ~(1 << (ps.bit_length() - 1))


def pg_map(pg):
    m = j(f"ceph pg map {pg}")
    return m["up"], m["acting"]


def pg_stats(name):
    out = j(f"ceph pg ls-by-pool {name}")
    return {s["pgid"]: s for s in (out["pg_stats"] if isinstance(out, dict) else out)}


def flags(state):
    return set(state.split("+"))


def wait(pred, what, timeout=600, step=2):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return
        time.sleep(step)
    raise Exception(f"timeout ({timeout} s) waiting for {what}")


def clean(name):
    p = pool(name)
    st = pg_stats(name)
    return (
        p["pg_num_pending"] == p["pg_num"]
        and len(st) == p["pg_num"]
        and all(s["state"] == "active+clean" for s in st.values())
    )


def wait_clean(*names, timeout=900):
    wait(lambda: all(clean(n) for n in names), f"{names} active+clean", timeout)


def mgr_current(name, pgs):
    """The mgr's stats of these PGs are active+clean and describe the mon's current mapping."""
    st = pg_stats(name)
    for pg in pgs:
        up, acting = pg_map(pg)
        s = st.get(pg)
        if not s or s["state"] != "active+clean" or s["up"] != up or s["acting"] != acting:
            return False
    return True


def create(name, pg, pgp, objs, size):
    S.succeed(
        f"ceph osd pool create {name} {pg} {pgp}",
        f"ceph osd pool set {name} pg_autoscale_mode off",
        f"ceph osd pool application enable {name} rados",
        f"test -e /tmp/obj{size} || head -c {size} /dev/urandom > /tmp/obj{size}",
    )
    wait(lambda: (lambda p: p["pg_num"] == pg and p["pg_placement_num"] == pgp)(pool(name)), f"{name} {pg}/{pgp}")
    wait_clean(name)
    OBJS[name] = (objs, size)
    S.succeed(f"for i in $(seq 1 {objs}); do rados -p {name} put o$i /tmp/obj{size}; done")
    wait_clean(name)


OBJS = {}


def age_pins(name):
    """Overwrite every object twice after pinning. The OSD a pin moved the PG away from may keep its copy, with no
    writes since an up-to-date one: then removing the pin needs no data and no merge waits. With the short PG logs of
    the test, two rounds put the old copy behind the log tail, so it needs backfill, as an old pin in production does."""
    n, size = OBJS[name]
    S.succeed(f"for r in 1 2; do for i in $(seq 1 {n}); do rados -p {name} put o$i /tmp/obj{size}; done; done")
    wait_clean(name)


def remove(*names):
    for n in names:
        S.succeed(f"ceph osd pool rm {n} {n} --yes-i-really-really-mean-it")


def upmaps(d=None):
    return {u["pgid"]: u["mappings"] for u in (d or dump()).get("pg_upmap_items", [])}


def outside(up, k=0):
    free = [o for o in OSDS if o not in up]
    return free[k % len(free)]


def pin_pair(name, s, t, slot=-1, k=0):
    """The same upmap on both PGs of a merge pair: the OSD in `slot` of their shared up set -> one outside it."""
    ps, pt = pgid(name, s), pgid(name, t)
    up = pg_map(pt)[0]
    assert pg_map(ps)[0] == up, (ps, pt, "not placed alike")
    x, y = up[slot], outside(up, k)
    S.succeed(f"ceph osd pg-upmap-items {ps} {x} {y}", f"ceph osd pg-upmap-items {pt} {x} {y}")


def log_count(pattern, osds=OSDS):
    n = 0
    for o in osds:
        out = S.succeed(f"grep -cF -- {json.dumps(pattern)} /var/log/ceph/ceph-osd.{o}.log || true").strip()
        n += int(out or 0)
    return n


def backoffs(pg, osds=OSDS):
    """C's back-off lines for one PG (psdout prefix `pg[<pgid>(`)."""
    out = S.succeed(
        "cat " + " ".join(f"/var/log/ceph/ceph-osd.{o}.log" for o in osds)
        + " | grep -F 'premerge needs backfill' | grep -cF " + json.dumps(f"pg[{pg}(") + " || true"
    ).strip()
    return int(out or 0)


def mgr_waits():
    out = S.succeed("grep -cF 'do not match osdmap' /var/log/ceph/ceph-mgr.x.log || true").strip()
    return int(out or 0)


def premerge_remapped(seen, pgs):
    return sorted({(pg, st) for pg in pgs for st in seen.get(pg, ()) if {"premerge", "remapped"} <= flags(st)})


def poll(names, seconds, until=None):
    """Sample the mgr's PG states and the mon's pg_num/pg_num_pending; return (states seen per PG, pending samples)."""
    seen, pending = {}, []
    pids = {str(pool(n)["pool"]) for n in names}
    end = time.time() + seconds
    while time.time() < end:
        d = dump()
        for n in names:
            p = pool(n, d)
            if p["pg_num_pending"] != p["pg_num"]:
                pending.append((n, d["epoch"], p["pg_num"], p["pg_num_pending"]))
        out = j("ceph pg ls")
        for s in (out["pg_stats"] if isinstance(out, dict) else out):
            if s["pgid"].split(".")[0] in pids:
                seen.setdefault(s["pgid"], set()).add(s["state"])
        if until and until():
            break
        time.sleep(0.5)
    return seen, pending


def up_osds():
    s = j("ceph osd stat")
    return s.get("osdmap", s)["num_up_osds"]


def diagnose(names):
    """What the mgr decided and what the OSDs saw, for a case that did not go as expected."""
    d = dump()
    pids = [str(pool(n, d)["pool"]) for n in names]
    for n in names:
        p = pool(n, d)
        print(f"DIAG {n}: pg_num {p['pg_num']} pending {p['pg_num_pending']} pgp {p['pg_placement_num']}")
    print("DIAG pg_temp", [t for t in d.get("pg_temp", []) if t["pgid"].split(".")[0] in pids])
    print("DIAG upmaps", {k: v for k, v in upmaps(d).items() if k.split(".")[0] in pids})
    pat = "|".join(f"pool {i} " for i in pids)
    print(S.succeed(f"grep -E '({pat})' /var/log/ceph/ceph-mgr.x.log | grep -vE 'pgp_num_target|still creating' | tail -n 80"))
    print(S.succeed("grep -hE 'premerge|ready_to_merge|merge' /var/log/ceph/ceph-osd.*.log | tail -n 60 || true"))
    print(S.succeed("ceph log last 60 info audit | grep -E 'pg_num|upmap' || true"))


MON_JSON = r"""
set -eu
c=$(readlink -f "$(command -v ceph)")
w="$(dirname "$c")/.ceph-wrapped"; [ -e "$w" ] || w=$c
py=$(head -n1 "$w" | sed 's/^#! *//; s/ .*//')
so=$(find /nix/store -maxdepth 7 -name 'rados.cpython-*.so' | head -n1)
cat > /run/mon-json <<EOS
#!/bin/sh
PYTHONPATH=$(dirname "$so") exec $py -c 'import json, sys, rados
c = rados.Rados(conffile="/etc/ceph/ceph.conf"); c.connect()
rc, out, err = c.mon_command(sys.argv[1], b"")
print(rc, err); sys.exit(1 if rc else 0)' "\$1"
EOS
chmod +x /run/mon-json
"""


def set_pg_num_actual(name, n):
    """`osd pool set <pool> pg_num_actual <n>` as the mgr sends it: the CLI's own command list does not take that var."""
    S.succeed("/run/mon-json " + json.dumps(json.dumps(
        {"prefix": "osd pool set", "pool": name, "var": "pg_num_actual", "val": str(n)})))


def result(case, **kv):
    print(f"RESULT case {case}: " + json.dumps(kv, sort_keys=True, default=sorted))


# --- cluster ---------------------------------------------------------------------------------------------------------

start_all()
S.wait_for_unit("multi-user.target")
S.succeed(
    "mkdir -p /var/lib/ceph/mon/ceph-a /var/lib/ceph/mgr/ceph-x /var/log/ceph /run/ceph",
    "ceph-authtool --create-keyring /tmp/mon.keyring --gen-key -n mon. --cap mon 'allow *'",
    f"monmaptool --create --addv a '[v2:{P['ip']}:3300,v1:{P['ip']}:6789]' --fsid {P['fsid']} /tmp/monmap",
    "ceph-mon --mkfs -i a --monmap /tmp/monmap --keyring /tmp/mon.keyring",
    "systemd-run --unit=ceph-mon-a ceph-mon -f -i a",
)
S.wait_until_succeeds("ceph --connect-timeout 10 mon stat", timeout=180)
S.succeed("systemd-run --setenv=PATH=$PATH --unit=ceph-mgr-x ceph-mgr -f -i x")
for o in OSDS:
    u = str(uuid.uuid4())
    S.succeed(
        f"mkdir -p /var/lib/ceph/osd/ceph-{o}",
        f"ceph osd new {u}",
        f"ceph-osd -i {o} --mkfs --osd-uuid {u}",
        f"systemd-run --unit=ceph-osd-{o} ceph-osd -f -i {o}",
    )
wait(lambda: up_osds() == len(OSDS), "all OSDs up", 300)
wait(lambda: j("ceph mgr stat")["available"], "an active mgr", 300)
S.succeed(MON_JSON, """/run/mon-json '{"prefix": "osd stat"}'""")
# only adjust_pgs() may change pg_num or place PGs
S.succeed("ceph osd set noautoscale")
# short PG logs for the pin cases (age_pins); case 2 runs with the defaults
SHORT_LOGS = {"osd_min_pg_log_entries": 5, "osd_max_pg_log_entries": 5, "osd_pg_log_trim_min": 1}
S.succeed(*[f"ceph config set osd {k} {v}" for k, v in SHORT_LOGS.items()])
S.wait_until_succeeds("ceph balancer off", timeout=300)
assert not j("ceph balancer status")["active"]
print(S.succeed("ceph versions; ceph -s"))


# --- cases -----------------------------------------------------------------------------------------------------------


def case_1():
    """The 11-25 race: identical pins on the next merge pairs, stripped by the mgr, merged on stale stats."""
    names = ["mp1", "mp2", "mp3"]  # merges are serial per pool; three pools give three independent tries
    for n in names:
        create(n, 16, 8, 200, 65536)
    pairs = [(s, parent(s)) for s in range(15, 11, -1)]  # 16 -> 12: (15,7), (14,6), (13,5), (12,4)
    for n in names:
        for s, t in pairs:
            pin_pair(n, s, t)
    wait_clean(*names)
    for n in names:
        age_pins(n)
    first = {n: [pgid(n, 15), pgid(n, 7)] for n in names}
    allpairs = {n: [pgid(n, x) for st in pairs for x in st] for n in names}
    wait(lambda: all(mgr_current(n, allpairs[n]) for n in names), "the mgr sees the pinned pairs clean in place", 120)
    # Reports go out every mgr_stats_period on each daemon's own timer; a period change does not reset it. After 8 s
    # every OSD has sent its last 5 s report, so the next is >= 22 s away; the strip and the next tick take 2-4 s.
    S.succeed("ceph config set mgr mgr_stats_period 30")
    time.sleep(8)
    S.succeed("ceph osd set nobackfill")
    waits0 = mgr_waits()
    S.succeed(" && ".join(f"ceph osd pool set {n} pg_num 12" for n in names))
    seen, pending = poll(names, 90)
    hits = {n: premerge_remapped(seen, first[n]) for n in names}
    stripped = {pg: sorted(seen.get(pg, ())) for n in names for pg in first[n]}
    result("1", phase="nobackfill", premerge_remapped=hits, pending_samples=len(pending), first_pairs=stripped,
           mgr_waits=mgr_waits() - waits0)
    if FIXED:
        assert not any(hits.values()), f"premerge+remapped with the fix: {hits}"
        assert not pending, f"a merge started on a pair that must backfill: {pending[:5]}"
        assert mgr_waits() > waits0, "the mgr never logged stale stats: the race was not set up"
        for n in names:
            u = upmaps()
            assert not any(pg in u for pg in first[n]), f"{n}: the first pair's pins were not stripped"
            last = j(f"ceph pg ls-by-pool {n}")
            last = {s["pgid"]: s["state"] for s in (last["pg_stats"] if isinstance(last, dict) else last)}
            for pg in first[n]:
                assert {"active", "remapped"} <= flags(last[pg]), f"{pg} is {last[pg]}, not active+remapped"
    else:
        stuck = [n for n in names if hits[n] and pool(n)["pg_num_pending"] != pool(n)["pg_num"]]
        result("1", stuck_at_end=stuck)
        assert stuck, "no pool still has its merge pending at the end of the poll: premerge was not stuck"
        if not any(hits.values()):
            print("DIAG pending samples", pending)
            diagnose(names)
        assert any(hits.values()), f"the race did not reproduce: states {stripped}"
    S.succeed("ceph config set mgr mgr_stats_period 5", "ceph osd unset nobackfill")
    t0 = time.time()
    seen2, _ = poll(names, 900 if not FIXED else 300,
                    until=lambda: all(pool(n)["pg_num"] == 12 and clean(n) for n in names))
    done = all(pool(n)["pg_num"] == 12 for n in names)
    hits2 = {n: premerge_remapped(seen2, allpairs[n]) for n in names}
    result("1", phase="backfill", seconds=round(time.time() - t0), reached_12=done, premerge_remapped=hits2)
    if FIXED:
        assert done, "pg_num did not reach 12 within 5 min after nobackfill was unset"
        assert not any(hits2.values()), f"premerge+remapped while finishing: {hits2}"
    wait_clean(*names, timeout=1800)
    remove(*names)


def merge_time(name, target, timeout=1800):
    t0 = time.time()
    S.succeed(f"ceph osd pool set {name} pg_num {target}")
    wait(lambda: pool(name)["pg_num"] == target and pool(name)["pg_num_pending"] == target, f"{name} at {target}",
         timeout)
    return time.time() - t0


def case_2():
    """No starvation and no back-off loop: merges under snap churn (~2 epochs/s) and writes take at most 2x + 60 s."""
    S.succeed(*[f"ceph config rm osd {k}" for k in SHORT_LOGS])
    # the mon proposes at most once per paxos_propose_interval (1 s); allow the ~2 epochs/s of the design
    S.succeed("ceph config set mon paxos_propose_interval 0.3")
    create("msq", 32, 16, 100, 4096)
    create("ms", 32, 16, 100, 16384)
    b0 = log_count("premerge needs backfill")
    quiet = merge_time("msq", 16)
    wait_clean("msq")
    S.succeed(
        # one loop per pool: a CLI call takes ~0.7 s, one loop alone makes ~1.3 epochs/s. Umbrella's CLI is slower (1.05
        # epochs/s with one loop per pool, run 49688044380): two loops per pool there
        *[f"systemd-run --setenv=PATH=$PATH --unit=churn-{p}-{n} bash -c 'i=0; while :; do "
          f"ceph osd pool mksnap {p} s{n}-$i; ceph osd pool rmsnap {p} s{n}-$i; i=$((i+1)); done'"
          for p in ("ms", "msq") for n in range(CHURN_LOOPS)],
        "systemd-run --setenv=PATH=$PATH --unit=writes bash -c 'for k in 1 2 3 4; do "
        "(while :; do rados -p ms put o$((RANDOM % 100)) /tmp/obj16384; done) & done; wait'",
    )
    e0 = dump()["epoch"]
    time.sleep(20)
    rate = (dump()["epoch"] - e0) / 20
    busy = merge_time("ms", 16)
    S.succeed("systemctl stop 'churn-*' writes")
    wait_clean("ms")
    backoffs_seen = log_count("premerge needs backfill") - b0
    result("2", quiet_s=round(quiet), busy_s=round(busy), epochs_per_s=round(rate, 2), backoffs=backoffs_seen)
    S.succeed("ceph config rm mon paxos_propose_interval")
    S.succeed(*[f"ceph config set osd {k} {v}" for k, v in SHORT_LOGS.items()])
    # observed 1.6-2.0 with paxos_propose_interval 0.3; Sage's case is "osdmap updates are happening", not a rate
    assert rate >= 1.2, f"the churn made only {rate:.2f} epochs/s"
    assert busy <= 2 * quiet + 60, f"merging under churn took {busy:.0f} s, quiet {quiet:.0f} s"
    assert backoffs_seen == 0, f"{backoffs_seen} back-offs of pairs the mgr let through"
    remove("msq", "ms")


def now():
    """The VM's clock: the mon, the mgr and this shell share it, so audit stamps compare with it."""
    return float(S.succeed("date +%s.%N"))


def stamp(e):
    s = e["stamp"].replace(" ", "T")
    for f in ("%Y-%m-%dT%H:%M:%S.%f%z", "%Y-%m-%dT%H:%M:%S%z"):
        try:
            return datetime.datetime.strptime(s, f).timestamp()
        except ValueError:
            pass
    raise ValueError(f"audit stamp {e['stamp']!r}")


def audit_info():
    """The audit channel's info entries. `log last N info audit` takes the channel's last N entries and then drops those
    below info (LogMonitor, quincy+), so `log last 1 info audit` is empty whenever the newest entry is a read-only
    command's debug line: a window is a time, never a "last entry"."""
    return j("ceph log last 1000 info audit")


def mgr_dispatches(name, pgs, entries):
    """The mgr's dispatches for this pool: (pg_num_actual entries, rm-pg-upmap entries)."""
    entries = [e for e in entries if "dispatch" in e["message"] and "entity='mgr." in e["message"]]
    pgnum = [e for e in entries if "pg_num_actual" in e["message"] and re.search(rf'"pool":\s*"{name}"', e["message"])]
    rm = [e for e in entries if "rm-pg-upmap" in e["message"]
          and any(re.search(rf'"pgid":\s*"{re.escape(pg)}"', e["message"]) for pg in pgs)]
    return pgnum, rm


def show(label, entries):
    for e in entries:
        print(f"AUDIT {label}: {e['stamp']} name={e.get('name')} seq={e['seq']} {e['message'][:220]}")


def case_3():
    """`nopgchange` keeps the mgr away from the pool: no pg_num step, no strip of the next pair's pins."""
    create("mf", 16, 8, 100, 4096)
    # the mon refuses a target on a frozen pool, so: target, then freeze (a merge started in between completes)
    S.succeed("ceph osd pool set mf pg_num 12 && ceph osd pool set mf nopgchange true")
    wait_clean("mf")
    p0 = pool("mf")
    s = p0["pg_num"] - 1
    t = parent(s)
    pin_pair("mf", s, t)
    wait_clean("mf")
    pins = [pgid("mf", s), pgid("mf", t)]
    if FIXED:
        assert all(pg in upmaps() for pg in pins)      # unpatched, the mgr has already stripped them
    pid = pool("mf")["pool"]
    skip = f"Pool {pid} has the flag NOPGCHANGE"      # 0027's skip, logged each mgr tick at debug_mgr 10
    skips0 = int(S.succeed(f"grep -cF {json.dumps(skip)} /var/log/ceph/ceph-mgr.x.log || true").strip() or 0)
    last = j("ceph log last 1 info audit")       # the old window start, for the record: often empty (see audit_info)
    since_seq = max([e["seq"] for e in last] or [0])
    print(f"AUDIT old window start: log last 1 info audit = {[(e['stamp'], e['seq']) for e in last]}")
    since = now()
    time.sleep(30)
    p1 = pool("mf")
    kept = [pg for pg in pins if pg in upmaps()]
    entries = audit_info()
    pgnum, rm = mgr_dispatches("mf", pins, entries)
    # the freeze as the mon logged it: our `nopgchange true` for the pool (its "finished" line if there is one)
    freeze = [e for e in entries if "nopgchange" in e["message"] and re.search(r'"pool":\s*"mf"', e["message"])
              and re.search(r'"val":\s*"true"', e["message"])]
    assert freeze, "the audit log has no `nopgchange true` for mf"
    show("freeze", freeze)
    frozen_at = max(stamp(e) for e in freeze)
    skipped_at = None       # unpatched there is no skip line
    if FIXED:
        first_skip = S.succeed(f"grep -m1 -F {json.dumps(skip)} /var/log/ceph/ceph-mgr.x.log | cut -d' ' -f1").strip()
        skipped_at = datetime.datetime.strptime(first_skip, "%Y-%m-%dT%H:%M:%S.%f%z").timestamp()
    skips = int(S.succeed(f"grep -cF {json.dumps(skip)} /var/log/ceph/ceph-mgr.x.log || true").strip() or 0) - skips0
    # every mgr dispatch for the pool, with when it came relative to the freeze and to this 30 s window
    for label, es in (("pg_num_actual", pgnum), ("rm-pg-upmap", rm)):
        show(label + " before-freeze", [e for e in es if stamp(e) < frozen_at])
        show(label + " frozen-before-window", [e for e in es if frozen_at <= stamp(e) < since])
        show(label + " in-window", [e for e in es if stamp(e) >= since])
    n_pgnum = len([e for e in pgnum if stamp(e) >= since])
    n_rm = len([e for e in rm if stamp(e) >= since])
    result("3", pg_num=(p0["pg_num"], p1["pg_num"]), pgp_num=(p0["pg_placement_num"], p1["pg_placement_num"]),
           pins_kept=kept, pg_num_actual_dispatches=n_pgnum, rm_upmap_dispatches=n_rm,
           pg_num_actual_before_freeze=len([e for e in pgnum if stamp(e) < frozen_at]),
           pg_num_actual_frozen_before_window=len([e for e in pgnum if frozen_at <= stamp(e) < since]),
           pg_num_actual_by_old_seq_window=len([e for e in pgnum if e["seq"] > since_seq]),
           pg_num_actual_after_first_skip=None if skipped_at is None else len([e for e in pgnum if stamp(e) > skipped_at]),
           skip_lines_in_window=skips)
    if FIXED:
        assert kept == pins, f"pins of a frozen pool were removed: kept {kept} of {pins}"
        assert (p1["pg_num"], p1["pg_placement_num"]) == (p0["pg_num"], p0["pg_placement_num"])
        assert n_pgnum == 0 and n_rm == 0, f"the mgr acted on a frozen pool: {n_pgnum} pg_num_actual, {n_rm} rm-pg-upmap"
        late = [e for e in pgnum + rm if stamp(e) > skipped_at]
        assert not late, f"the mgr dispatched for mf after it first skipped the pool: {[e['message'][:120] for e in late]}"
        assert skips >= 10, f"only {skips} skip lines in 30 s: the mgr did not visit the frozen pool each tick"
    else:
        assert not kept and n_pgnum >= 5, "unpatched mgr did not strip/resend on the frozen pool"
    S.succeed("ceph osd pool set mf nopgchange false")
    remove("mf")


def strip_and_wait_remapped(name, pgs):
    S.succeed(*[f"ceph osd rm-pg-upmap-items {pg}" for pg in pgs])

    def remapped():
        st = pg_stats(name)
        temps = {t["pgid"] for t in dump().get("pg_temp", [])}
        return all(pg in temps and {"active", "remapped"} <= flags(st[pg]["state"]) for pg in pgs)

    wait(remapped, f"{pgs} active+remapped with a pg_temp", 120)


def backed_off(name, pg, n0, primary):
    """The mon has backed the merge off (pg_num_pending == pg_num) and the OSD logged C's line for the PG."""
    p = pool(name)
    return p["pg_num_pending"] == p["pg_num"] and backoffs(pg, [primary]) > n0


def consumed(osd, epoch):
    return int(j(f"ceph tell osd.{osd} status")["newest_map"]) >= epoch     # a string in 20.2.5's output


def case_4():
    """C: a manual pg_num_actual on a pair that must backfill is backed off, and the pair backfills while active."""
    create("mc", 16, 8, 200, 65536)
    pin_pair("mc", 15, 7)
    wait_clean("mc")
    age_pins("mc")
    ps, pt = pgid("mc", 15), pgid("mc", 7)
    S.succeed("ceph osd set nobackfill")
    strip_and_wait_remapped("mc", [ps, pt])
    prim = pg_map(pt)[1][0]
    n0 = backoffs(pt, [prim]) + backoffs(ps, OSDS)
    set_pg_num_actual("mc", 15)
    if FIXED:
        wait(lambda: pool("mc")["pg_num_pending"] == 16 and backoffs(pt, [prim]) + backoffs(ps, OSDS) > n0,
             "the back-off", 30, 1)
        wait(lambda: all({"active", "remapped"} <= flags(st) and "premerge" not in flags(st)
                         for st in (pg_stats("mc")[pg]["state"] for pg in (ps, pt))),
             "both PGs active+remapped again", 60)
        result("4", backed_off=True, states={pg: pg_stats("mc")[pg]["state"] for pg in (ps, pt)})
    else:
        seen, pending = poll(["mc"], 60)
        hits = premerge_remapped(seen, [ps, pt])
        result("4", premerge_remapped=hits, pending_samples=len(pending))
        assert hits and pool("mc")["pg_num_pending"] == 15, "unpatched: expected a pair stuck premerge+remapped"
    S.succeed("ceph osd unset nobackfill")
    wait_clean("mc", timeout=1800)
    remove("mc")


def case_4b():
    """C's bookkeeping: a second back-off of a pair whose target and source have different primaries is sent."""
    create("mc2", 16, 8, 200, 65536)
    ps, pt = pgid("mc2", 15), pgid("mc2", 7)
    up = pg_map(pt)[0]
    S.succeed(f"ceph osd pg-upmap-items {pt} {up[0]} {outside(up)}")  # only the target, its primary slot
    wait_clean("mc2")
    age_pins("mc2")
    S.succeed("ceph osd set nobackfill")
    strip_and_wait_remapped("mc2", [pt])
    src_prim, tgt_prim = pg_map(ps)[1][0], pg_map(pt)[1][0]
    assert src_prim != tgt_prim, f"source and target share primary osd.{src_prim}: the case is not set up"
    rounds = []
    for attempt in (1, 2):
        n0 = backoffs(pt, [tgt_prim])
        set_pg_num_actual("mc2", 15)
        wait(lambda: backed_off("mc2", pt, n0, tgt_prim), f"back-off {attempt}", 30, 1)
        e = dump()["epoch"]
        # the next attempt must not land in the same map batch as this back-off on the target's primary
        wait(lambda: consumed(tgt_prim, e), f"osd.{tgt_prim} at e{e}", 60)
        wait(lambda: "premerge" not in flags(pg_stats("mc2")[pt]["state"]), f"{pt} out of premerge", 60)
        rounds.append({"attempt": attempt, "epoch": e, "target_state": pg_stats("mc2")[pt]["state"]})
    result("4b", source_primary=src_prim, target_primary=tgt_prim, rounds=rounds)
    S.succeed("ceph osd unset nobackfill")
    wait_clean("mc2", timeout=1800)
    remove("mc2")


def case_5():
    """C's latch: strip and pg_num_actual at once, 20 times, tiny PGs, no nobackfill; no OSD asserts."""
    create("ml", 16, 8, 32, 4096)
    ps, pt = pgid("ml", 15), pgid("ml", 7)
    S.succeed("ceph config set osd debug_osd 10")
    latched0 = log_count("not clean or reported not ready")
    for i in range(20):
        pin_pair("ml", 15, 7, k=i)
        wait_clean("ml")
        age_pins("ml")
        # at once: the PGs are tiny, so backfill may end inside the premerge interval, before the back-off map
        S.succeed(f"ceph osd rm-pg-upmap-items {ps} & ceph osd rm-pg-upmap-items {pt} & "
                  + "/run/mon-json " + json.dumps(json.dumps({"prefix": "osd pool set", "pool": "ml", "var": "pg_num_actual",
                                                         "val": "15"})) + " & wait")
        # target pg_num stays 16: a merge that did complete is split back by the mgr
        wait(lambda: pool("ml")["pg_num"] == 16 and clean("ml"), f"round {i}: ml clean at 16", 300)
        assert up_osds() == len(OSDS), f"an OSD went down in round {i}"
    S.succeed("ceph config rm osd debug_osd")
    latched, nb = log_count("not clean or reported not ready") - latched0, backoffs(pt) + backoffs(ps)
    result("5", rounds=20, latch_lines=latched, backoffs=nb, latch_exercised=latched > 0)
    assert nb > 0, "no back-off in 20 rounds: the case did not exercise 0029"
    remove("ml")


for c in CASES:
    print(f"=== case {c} ({'fixed' if FIXED else 'race'})")
    {"1": case_1, "2": case_2, "3": case_3, "4": case_4, "4b": case_4b, "5": case_5}[c]()

# --- end: every daemon alive, no PG inactive -------------------------------------------------------------------------
for u in ["ceph-mon-a", "ceph-mgr-x"] + [f"ceph-osd-{o}" for o in OSDS]:
    S.succeed(f"systemctl is-active {u}")
assert up_osds() == len(OSDS)
for name in [p["pool_name"] for p in dump()["pools"]]:
    bad = {k: v["state"] for k, v in pg_stats(name).items() if "active" not in flags(v["state"])}
    assert not bad, f"inactive PGs at the end: {bad}"
for o in OSDS:
    S.fail(f"grep -E 'FAILED (ceph_)?assert|Caught signal' /var/log/ceph/ceph-osd.{o}.log")
print("RESULT all cases passed")
