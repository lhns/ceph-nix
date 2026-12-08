"""Client-side workloads of the cephfs-stat-stall VM test; prints JSON.

load.py stat PATH...                      stat each path, timed
load.py listat DIR                        readdir, then stat every entry (f0, f1, ... in order), timed
load.py write DIR N SIZE CHUNKS SPAN      N files of SIZE bytes in CHUNKS writes each, spread over SPAN seconds
load.py sample-dirty OUT SECONDS          Dirty/Writeback of /proc/meminfo every 0.25 s into OUT (JSON lines)
"""

import json
import os
import sys
import time


def stat(paths):
    out = []
    for p in paths:
        t = time.time()
        t0 = time.monotonic()
        os.stat(p)
        out.append({"path": p, "t": t, "dur": time.monotonic() - t0})
    return out


def order(name):
    return (0, int(name[1:])) if name[1:].isdigit() else (1, name)


def main():
    cmd = sys.argv[1]
    if cmd == "stat":
        res = stat(sys.argv[2:])
    elif cmd == "listat":
        d = sys.argv[2]
        res = stat([os.path.join(d, n) for n in sorted(os.listdir(d), key=order)])
    elif cmd == "write":
        d, n, size, chunks, span = sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), float(sys.argv[6])
        buf = os.urandom(size // chunks)
        res = []
        for i in range(n):
            t0 = time.monotonic()
            fd = os.open(os.path.join(d, "f%d" % i), os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
            for _ in range(chunks):
                os.write(fd, buf)
            os.close(fd)
            res.append({"i": i, "t": time.time(), "dur": time.monotonic() - t0})
            time.sleep(max(0.0, span / n - (time.monotonic() - t0)))
    elif cmd == "sample-dirty":
        end = time.monotonic() + float(sys.argv[3])
        with open(sys.argv[2], "w") as out:
            while time.monotonic() < end:
                m = dict(line.split(":", 1) for line in open("/proc/meminfo"))
                kb = {k: int(m[k].split()[0]) for k in ("Dirty", "Writeback")}
                out.write(json.dumps({"t": time.time(), **kb}) + "\n")
                out.flush()
                time.sleep(0.25)
        return
    else:
        sys.exit("unknown command " + cmd)
    print(json.dumps(res))


main()
