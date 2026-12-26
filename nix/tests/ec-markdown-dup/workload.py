# Client of ec-markdown-dup (runs in the VM with the rados module, `/run/pyrados`): CLS calls in a loop on 8 objects of
# pool $POOL (cls_lock lock/unlock: an xattr-only write; cls_hello turn_it_to_11: reads and rewrites the object).
#   workload.py LOOP SECONDS
# Errors are retried (OSDs are marked down all the time); only the OSDs' state is checked, by the driver.
import os
import sys
import time

import rados

loop, seconds = sys.argv[1], int(sys.argv[2])
c = rados.Rados(conffile="/etc/ceph/ceph.conf")
c.connect()
io = c.open_ioctx(os.environ["POOL"])
names = [f"cls-{loop}-{i}" for i in range(8)]
for n in names:
    io.write_full(n, b"hello markdown %s " % n.encode() * 40)
end = time.time() + seconds
calls = 0
while time.time() < end:
    for n in names:
        try:
            io.lock_exclusive(n, "l", "c")
            io.unlock(n, "l", "c")
            calls += 1
        except rados.Error:
            time.sleep(0.1)
        try:
            # 20.2 refuses a reading CLS method on EC (EOPNOTSUPP); 21.x runs it as a coroutine
            io.execute(n, "hello", "turn_it_to_11", b"")
        except rados.Error:
            pass
print("calls", calls)
