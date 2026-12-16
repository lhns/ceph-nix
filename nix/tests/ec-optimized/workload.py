# Client side of ec-optimized (runs in the VM with the rados module, `/run/pyrados`). The expected content of every
# object is kept as a file under STATE (head/ and snap-<id>/), so each check compares bytes, not a checksum of a model.
#   write N                 N objects of 1-3 MiB (random)
#   overwrite SEED K        unaligned partial overwrites and appends on K objects, under the current snap context
#   snap                    a self-managed snapshot (as CephFS takes them); prints its id
#   rmsnap ID               removes it (the OSDs then trim its clones)
#   verify [ID]             reads every object (head, or as of snapshot ID) and compares
#   cls SECONDS             CLS calls in a loop (the coroutine path of optimized EC on 21.x): cls_lock lock/unlock
#                           and cls_hello turn_it_to_11 (reads the object and writes it back); result in STATE/cls.json
import errno
import json
import os
import random
import shutil
import sys
import time

import rados

POOL = "ecopt"
STATE = "/var/lib/ectest"
HEAD = f"{STATE}/head"
SNAPS = f"{STATE}/snaps.json"


def ioctx():
    c = rados.Rados(conffile="/etc/ceph/ceph.conf")
    c.connect()
    io = c.open_ioctx(POOL)
    snaps = load_snaps()
    if snaps:
        io.set_self_managed_snap_write(sorted(snaps, reverse=True))
    return io


def load_snaps():
    return json.load(open(SNAPS)) if os.path.exists(SNAPS) else []


def objects():
    return sorted(os.listdir(HEAD))


def read_all(io, name):
    out, off = b"", 0
    while True:
        chunk = io.read(name, 4 << 20, off)
        if not chunk:
            return out
        out += chunk
        off += len(chunk)


def write(n):
    os.makedirs(HEAD, exist_ok=True)
    io = ioctx()
    rnd = random.Random(1)
    for i in range(n):
        data = rnd.randbytes(rnd.randint(1 << 20, 3 << 20))
        io.write_full(f"obj-{i}", data)
        open(f"{HEAD}/obj-{i}", "wb").write(data)


def overwrite(seed, k):
    io = ioctx()
    rnd = random.Random(seed)
    for name in rnd.sample(objects(), k):
        cur = bytearray(open(f"{HEAD}/{name}", "rb").read())
        for _ in range(3):
            off = rnd.randint(0, len(cur) - 1)
            data = rnd.randbytes(rnd.randint(1, 200000))
            io.write(name, data, off)
            cur[off:off + len(data)] = data
        tail = rnd.randbytes(rnd.randint(1, 70000))
        io.append(name, tail)
        cur += tail
        open(f"{HEAD}/{name}", "wb").write(bytes(cur))


def snap():
    io = ioctx()
    sid = io.create_self_managed_snap()
    snaps = load_snaps() + [sid]
    json.dump(snaps, open(SNAPS, "w"))
    shutil.copytree(HEAD, f"{STATE}/snap-{sid}")
    print(sid)


def rmsnap(sid):
    io = ioctx()
    io.remove_self_managed_snap(sid)
    json.dump([s for s in load_snaps() if s != sid], open(SNAPS, "w"))


def verify(sid=None):
    io = ioctx()
    ref = HEAD
    if sid is not None:
        io.set_read(sid)
        ref = f"{STATE}/snap-{sid}"
    bad = []
    for name in sorted(os.listdir(ref)):
        want = open(f"{ref}/{name}", "rb").read()
        got = read_all(io, name)
        if got != want:
            bad.append((name, len(want), len(got)))
    print(json.dumps({"snap": sid, "objects": len(os.listdir(ref)), "bad": bad}))
    sys.exit(1 if bad else 0)


def cls_content(i):
    # under 1100 bytes: turn_it_to_11 reads (and rewrites) only the first 1100
    return b"hello coroutine %d " % i * 40


def cls(seconds):
    io = ioctx()
    for i in range(8):
        io.write_full(f"cls-{i}", cls_content(i))
    counts = {"lock": 0, "turn_it_to_11": 0}
    errors = {}
    end = time.time() + seconds
    while time.time() < end:
        for i in range(8):
            name = f"cls-{i}"
            try:
                io.lock_exclusive(name, "l", "c")
                io.unlock(name, "l", "c")
                counts["lock"] += 1
            except rados.Error as e:
                errors.setdefault("lock", []).append(str(e))
            try:
                io.execute(name, "hello", "turn_it_to_11", b"")
                counts["turn_it_to_11"] += 1
            except rados.Error as e:
                errors.setdefault("turn_it_to_11", []).append(
                    getattr(e, "errno", None) or str(e))
    upper = all(read_all(io, f"cls-{i}") == (cls_content(i)).upper()
                for i in range(8)) if counts["turn_it_to_11"] else None
    res = {"counts": counts, "errors": {k: v[:5] for k, v in errors.items()},
           "error_counts": {k: len(v) for k, v in errors.items()}, "uppercase": upper,
           "eopnotsupp": errno.EOPNOTSUPP}
    json.dump(res, open(f"{STATE}/cls.json", "w"))
    print(json.dumps(res))


cmd, args = sys.argv[1], sys.argv[2:]
if cmd == "write":
    write(int(args[0]))
elif cmd == "overwrite":
    overwrite(int(args[0]), int(args[1]))
elif cmd == "snap":
    snap()
elif cmd == "rmsnap":
    rmsnap(int(args[0]))
elif cmd == "verify":
    verify(int(args[0]) if args else None)
elif cmd == "cls":
    cls(int(args[0]))
else:
    raise SystemExit(f"unknown command {cmd}")
