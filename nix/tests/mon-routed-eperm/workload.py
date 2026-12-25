# Client side of mon-routed-eperm (runs in the VM with the rados module, `/run/pyrados`):
# `workload.py CLIENT MON THREADS STOPFILE OUTFILE`. librados hunts across all mons of the monmap, so mon_host cannot
# pin a session: connect until MON lists this client's global id (asked of that mon by an admin handle). Then THREADS
# threads loop create/remove of a self-managed snap (two pool ops to the mon) until STOPFILE exists. OUTFILE gets
# `PINNED ...`, then `<time> <thread> <op> <rc> <seconds>` per op (rc 0 or -errno), then `END ...`.
import json
import os
import sys
import threading
import time

import rados

NAME, MON, THREADS, STOP, OUT = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
CONF = "/etc/ceph/ceph.conf"
POOL = "rt"
out = open(OUT, "w", buffering=1)
lock = threading.Lock()


def log(line):
    with lock:
        out.write(line + "\n")


def session_mon(admin, gid, mons):
    """The mon (of `mons`) that has a session with this global id, or None."""
    for m in mons:
        rc, buf, err = admin.mon_command(json.dumps({"prefix": "sessions", "format": "json"}), b"", timeout=20, target=m)
        if rc == 0 and any(int(s.get("global_id", -1)) == gid for s in json.loads(buf)):
            return m
    return None


def connect(admin):
    for attempt in range(1, 41):
        c = rados.Rados(name=f"client.{NAME}", conffile=CONF, conf={"rados_mon_op_timeout": "120"})
        c.connect()
        gid = c.get_instance_id()
        if session_mon(admin, gid, [MON]):
            return c, gid, attempt
        c.shutdown()
        time.sleep(0.5)
    raise SystemExit(f"could not pin client.{NAME} to mon.{MON} in 40 connects")


def loop(c, tid):
    io = c.open_ioctx(POOL)
    while not os.path.exists(STOP):
        for op in ("create", "remove"):
            t0 = time.time()
            rc = 0
            try:
                if op == "create":
                    snap = io.create_self_managed_snap()
                else:
                    io.remove_self_managed_snap(snap)
            except rados.Error as e:
                rc = -(getattr(e, "errno", None) or 1000)
            log(f"{t0:.3f} {tid} {op} {rc} {time.time() - t0:.3f}")
            if rc:
                break
        time.sleep(0.5)
    io.close()


admin = rados.Rados(name="client.admin", conffile=CONF)
admin.connect()
client, gid, attempt = connect(admin)
log(f"PINNED client.{NAME} gid={gid} mon={MON} connects={attempt}")
threads = [threading.Thread(target=loop, args=(client, i)) for i in range(THREADS)]
for t in threads:
    t.start()
for t in threads:
    t.join()
rc, buf, err = admin.mon_command(json.dumps({"prefix": "mon dump", "format": "json"}), b"", timeout=20)
log(f"END client.{NAME} session_on_mon={session_mon(admin, gid, [m['name'] for m in json.loads(buf)['mons']])}")
client.shutdown()
admin.shutdown()
