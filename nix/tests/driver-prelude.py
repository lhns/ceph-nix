# Prepended to the test scripts of osd-cluster.nix, mon-routed-eperm.nix and pg-merge-race.nix (NixOS test driver;
# `json` and `P` are defined before it). Defines `S` (the node), `wait`, `j`, `PYRADOS`, and `MON_JSON` with
# `mon_json` (the latter two need `S.succeed(PYRADOS, MON_JSON)` first).
import time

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


# `/run/mon-json.py MONCMD_JSON` (run it with /run/pyrados): a mon command as JSON, for vars the CLI's own command list
# does not take (e.g. pg_num_actual). Prints "rc err" and exits 1 on rc != 0.
MON_JSON_PY = r"""
import rados, sys
c = rados.Rados(conffile="/etc/ceph/ceph.conf"); c.connect()
rc, out, err = c.mon_command(sys.argv[1], b"")
print(rc, err); sys.exit(1 if rc else 0)
"""
MON_JSON = f"cat > /run/mon-json.py <<'EOF'\n{MON_JSON_PY}\nEOF"


def mon_json(cmd):
    S.succeed("/run/pyrados /run/mon-json.py " + json.dumps(json.dumps(cmd)))
