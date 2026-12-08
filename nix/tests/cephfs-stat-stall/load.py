"""Client-side workloads of the cephfs-stat-stall VM test.

load.py write DIR N SIZE CHUNKS SPAN      N files f0, f1, ... of SIZE bytes in CHUNKS writes each, over SPAN seconds
load.py listat DIR                        readdir, then stat every entry in order; prints the durations (s) as JSON
"""

import json
import os
import sys
import time


def main():
    cmd = sys.argv[1]
    if cmd == "listat":
        d = sys.argv[2]
        durs = []
        for n in sorted(os.listdir(d), key=lambda n: int(n[1:])):
            t0 = time.monotonic()
            os.stat(os.path.join(d, n))
            durs.append(time.monotonic() - t0)
        print(json.dumps(durs))
    elif cmd == "write":
        d, n, size, chunks, span = sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), float(sys.argv[6])
        buf = os.urandom(size // chunks)
        for i in range(n):
            t0 = time.monotonic()
            fd = os.open(os.path.join(d, "f%d" % i), os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o644)
            for _ in range(chunks):
                os.write(fd, buf)
            os.close(fd)
            time.sleep(max(0.0, span / n - (time.monotonic() - t0)))
    else:
        sys.exit("unknown command " + cmd)


main()
