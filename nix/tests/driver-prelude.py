# Prepended to the test scripts of osd-cluster.nix and mon-routed-eperm.nix (NixOS test driver; `json` and `P` are
# defined before it).
import time

S = server  # noqa: F821 (the test driver defines the node)


def wait(pred, what, timeout=600, step=2):
    end = time.time() + timeout
    while time.time() < end:
        if pred():
            return
        time.sleep(step)
    raise Exception(f"timeout ({timeout} s) waiting for {what}")


# `/run/pyrados SCRIPT ARGS...`: Python with the rados module of the Ceph package (its CLI's interpreter)
PYRADOS = r"""
set -eu
c=$(readlink -f "$(command -v ceph)")
w="$(dirname "$c")/.ceph-wrapped"; [ -e "$w" ] || w=$c
py=$(head -n1 "$w" | sed 's/^#! *//; s/ .*//')
so=$(find /nix/store -maxdepth 7 -name 'rados.cpython-*.so' | head -n1)
cat > /run/pyrados <<EOS
#!/bin/sh
PYTHONPATH=$(dirname "$so") exec $py "\$@"
EOS
chmod +x /run/pyrados
"""
