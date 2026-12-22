# Client side of ec-coroutine-leak (runs in the VM with the rados module, `/run/pyrados`):
#   workload.py POOL KIND N   N CLS calls (cls_hello) on POOL; prints a JSON count of the results
# KIND missing: `replay` (a reading method) on objects that do not exist: the op ends with ENOENT before any method
#               runs, so it never yields
# KIND existing: `say_hello` on objects that exist: the method runs and returns without a read through the EC backend
import errno
import json
import sys
from collections import Counter

import rados

pool, kind, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
c = rados.Rados(conffile="/etc/ceph/ceph.conf")
c.connect()
io = c.open_ioctx(pool)
if kind == "existing":
    for i in range(64):
        io.write_full(f"present-{i}", b"x" * 4096)
method = {"missing": "replay", "existing": "say_hello"}[kind]
res = Counter()
for i in range(n):
    name = f"missing-{i}" if kind == "missing" else f"present-{i % 64}"
    try:
        io.execute(name, "hello", method, b"")
        res["ok"] += 1
    except rados.Error as e:
        res[errno.errorcode.get(getattr(e, "errno", 0), str(e))] += 1
print(json.dumps(res))
