#!/usr/bin/env bash
# Ceph's device health runs `sudo smartctl ...` and `sudo nvme ... smart-log-add ...` as user ceph, the uid the OSD drops
# to (ADR 0002). Checks, in the image and as cephadm runs OSDs (privileged), that sudo is setuid root and grants exactly
# those two command shapes to uid 167, without needing a SMART-capable disk.
#   sudo-smart.sh IMAGE
set -uo pipefail
img=$1
rc=0
fail() { echo "FAIL: $*"; rc=1; }
as_ceph() { docker run --rm --privileged --entrypoint setpriv "$img" --reuid=167 --regid=167 --init-groups "$@" </dev/null 2>&1; }

mode=$(docker run --rm --entrypoint stat "$img" -c '%a %U:%G' /usr/bin/sudo </dev/null)
echo "/usr/bin/sudo: $mode"
[ "$mode" = "4111 root:root" ] || fail "/usr/bin/sudo is '$mode', expected '4111 root:root'"
files=$(docker run --rm --entrypoint stat "$img" -c '%n %a %U:%G' /etc/sudoers /etc/sudoers.d/ceph-smartctl </dev/null)
echo "$files"
[ "$files" = "$(printf '%s\n' '/etc/sudoers 440 root:root' '/etc/sudoers.d/ceph-smartctl 440 root:root')" ] || fail "sudoers files: $files"

# the command lines of src/common/blkdev.cc, with the program names as Ceph gives them (sudo resolves them through
# secure_path)
allowed() {
	out=$(as_ceph sudo -n -l "$@"); r=$?
	echo "\$ sudo -l $* -> rc=$r: $out"
	[ $r -eq 0 ] || fail "sudo refuses: $*"
}
refused() {
	out=$(as_ceph sudo -n -l "$@"); r=$?
	echo "\$ sudo -l $* -> rc=$r: $out"
	[ $r -ne 0 ] || fail "sudo grants a command it must not: $*"
}
allowed smartctl -x --json=o /dev/sda
allowed smartctl -x --json=o /dev/nvme0n1
allowed nvme intel smart-log-add --json /dev/nvme0n1
refused smartctl -a /dev/sda
refused nvme list
refused id
refused /usr/bin/bash -c id

# the real thing: sudo runs smartctl as root (the exit status and message are the device's, not sudo's)
out=$(as_ceph sudo -n smartctl -x --json=o /dev/null); r=$?
echo "\$ sudo smartctl -x --json=o /dev/null -> rc=$r: $out"
grep -q '"smartctl"' <<<"$out" || fail "no smartctl JSON, sudo did not run it: $out"
grep -qiE 'password is required|not allowed|may not run|setuid|unable to' <<<"$out" && fail "sudo refused: $out"

echo "RESULT sudo-smart -> $([ $rc -eq 0 ] && echo OK || echo FAILED)"
exit $rc
