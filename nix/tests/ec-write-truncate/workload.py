# Client side of ec-write-truncate (runs in the VM with the rados module, `/run/pyrados`): `workload.py POOL STRIPE`.
# Each case is ONE compound write op (writes and truncates in order) on a fresh object of four stripes filled with
# non-zero bytes; the object is read back and compared with what POSIX semantics give (ops apply in order, truncate
# down drops bytes, truncate up extends with zeros). Prints one PASS/FAIL line per case, exits 1 if any failed.
import random
import sys

import rados

pool, SW = sys.argv[1], int(sys.argv[2])
N = 4 * SW
H = SW // 2
Q = SW // 4


def cases():
    # (name, ops): ("w", offset, length) or ("t", size)
    return [
        ("write in the last surviving stripe, then truncate mid-stripe", [("w", 2 * SW + 10, 100), ("t", 2 * SW + H)]),
        ("truncate mid-stripe, then write in that stripe", [("t", 2 * SW + H), ("w", 2 * SW + 10, 100)]),
        ("write in an earlier stripe, truncate mid-stripe", [("w", 10, 100), ("t", 2 * SW + H)]),
        ("write spanning the truncate point, then truncate", [("w", 2 * SW + Q, H), ("t", 2 * SW + H)]),
        ("truncate, then write spanning the truncate point", [("t", 2 * SW + H), ("w", 2 * SW + Q, H)]),
        ("truncate to 1 byte below the end, write in the last stripe", [("t", N - 1), ("w", 3 * SW, 10)]),
        ("write 1 byte, truncate 1 byte above it", [("w", SW + 1, 1), ("t", SW + 2)]),
        ("write at the stripe start, truncate 1 byte in", [("w", 3 * SW, 8), ("t", 3 * SW + 1)]),
        ("write, truncate mid-stripe, then up", [("w", 2 * SW + 5, 20), ("t", 2 * SW + H), ("t", N)]),
        ("truncate down, write, truncate up", [("t", SW + H), ("w", SW + 100, 100), ("t", N)]),
        ("write at 0, grow", [("w", 0, 1), ("t", 5 * SW)]),
        ("write, truncate to 0, write", [("w", 100, 50), ("t", 0), ("w", 100, 50)]),
        ("write at the stripe boundary, aligned truncate (control)", [("w", 2 * SW - 10, 5), ("t", 2 * SW)]),
        ("write, truncate mid-stripe, truncate up, write", [("w", 3 * SW + 7, 30), ("t", 3 * SW + H), ("t", N), ("w", 3 * SW + 1, 3)]),
    ]


def expected(base, ops, rnd):
    cur, wr = bytearray(base), []
    for op in ops:
        if op[0] == "w":
            data = rnd.randbytes(op[2])
            wr.append(data)
            if op[1] > len(cur):
                cur += bytes(op[1] - len(cur))
            cur[op[1]:op[1] + len(data)] = data
        else:
            cur = cur[:op[1]] + bytes(max(0, op[1] - len(cur)))
    return bytes(cur), wr


c = rados.Rados(conffile="/etc/ceph/ceph.conf")
c.connect()
io = c.open_ioctx(pool)
rnd = random.Random(7)
failed = 0
for i, (name, ops) in enumerate(cases()):
    oid = f"wt-{i}"
    base = bytes(rnd.choices(range(1, 256), k=N))
    io.write_full(oid, base)
    want, writes = expected(base, ops, random.Random(i))
    with rados.WriteOpCtx() as op:
        w = iter(writes)
        for o in ops:
            if o[0] == "w":
                op.write(next(w), o[1])
            else:
                op.truncate(o[1])
        io.operate_write_op(op, oid)
    got = io.read(oid, 8 * SW, 0)
    desc = " ".join(f"w{o[1]}+{o[2]}" if o[0] == "w" else f"t{o[1]}" for o in ops)
    if got == want:
        print(f"PASS {pool} case {i} [{name}] ({desc})")
    else:
        failed += 1
        d = next((k for k in range(min(len(got), len(want))) if got[k] != want[k]), min(len(got), len(want)))
        print(f"FAIL {pool} case {i} [{name}] ({desc}): first difference at offset {d} "
              f"(stripe {d // SW}, +{d % SW}), size {len(got)} want {len(want)}, got {got[d:d + 4].hex()} want {want[d:d + 4].hex()}")
print(f"{pool}: {len(cases()) - failed} passed, {failed} failed (stripe width {SW})")
sys.exit(1 if failed else 0)
