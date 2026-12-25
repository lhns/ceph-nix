#!/usr/bin/env bash
# Functional test of the image through cephadm, on a throwaway Ubuntu runner (ADR 0006).
#   cephadm.sh IMAGE_TARBALL        docker-archive tarball, optionally zstd-compressed
# Env: SKIP_ISCSI=1           skip the iSCSI gateway leg (images without ceph-iscsi)
#      ARTIFACT_DIR            where logs go on failure (default ./cephadm-logs)
# Allowed health warnings: none, except ALLOWED_WARNINGS (space separated check names) and the known nfs-ganesha
# stray (tests/lib.sh) at the end. HEALTH_OK is required after the OSDs are up.
set -Eeuo pipefail
tarball=$(realpath "$1")
here=$(cd "$(dirname "$0")" && pwd)
art=${ARTIFACT_DIR:-$PWD/cephadm-logs}
work=$(sudo mktemp -d /mnt/cephadm-test.XXXX)
sudo chown "$USER" "$work"
mkdir -p "$art"
tool_image=localhost:5000/ceph:test
# shellcheck source=lib.sh
. "$here/lib.sh"
trap 'rc=$?; [ $rc -eq 0 ] || collect; exit $rc' EXIT

# grep -q on a pipe can SIGPIPE the producer, which pipefail turns into a failure: capture first
exporter_up() { local m; m=$(curl -sf http://127.0.0.1:9926/metrics) && grep -q '^ceph_' <<<"$m"; }
# cephadm sets osd_memory_target for the host (section osd, mask host:<name>) from the host's memory
osd_target() { tbx ceph config dump -f json | jq -r '[.[] | select(.name == "osd_memory_target" and (.mask | startswith("host:")))][0].value // empty'; }
osd_target_new() { local v; v=$(osd_target) && [ -n "$v" ] && [ "$v" != "$1" ]; } # osd_target_new OLD
osds_in_cache() { [ "$(tbx ceph orch ps --daemon-type osd -f json | jq '[.[] | select(.status_desc == "running")] | length')" = 3 ]; }
osd_target_live() { # the OSD runs with the value cephadm set
	local live
	live=$(tbx ceph tell osd.0 config get osd_memory_target -f json | jq -r .osd_memory_target)
	[ "$live" = "$(osd_target)" ]
}

step "host packages"
host_setup open-iscsi "target_core_user iscsi_target_mod iscsi_tcp"
endstep

step "registry and image"
registry_setup
loaded=$(zstd -dcf "$tarball" | sudo podman load | sed -n 's/^Loaded image: //p' | head -n1)
echo "loaded $loaded"
sudo podman tag "$loaded" "$tool_image"
sudo podman push --tls-verify=false "$tool_image"
# the cephadm shipped in the image, as the orchestrator would use it
sudo podman run --rm --entrypoint cat "$tool_image" /usr/sbin/cephadm >"$work/cephadm"
chmod +x "$work/cephadm"
sudo "$work/cephadm" version
# what the mgr's upgrade check reads (patch 0039): inspect-image reports the image's labels, with the declared CPU level
sudo "$work/cephadm" --image "$tool_image" inspect-image | tee "$work/inspect.json"
jq -e '.labels.CEPH_MIN_X86_64_ISA_LEVEL == "x86-64-v2"' "$work/inspect.json"
endstep

step "device-light and blink-disk: logic with a fake lsmcli and ceph, on loop devices"
ENGINE="sudo podman" "$here/device-light.sh" "$tool_image"
endstep

step "bootstrap"
ip=$(hostname -I | awk '{print $1}')
sudo "$work/cephadm" --image "$tool_image" bootstrap --mon-ip "$ip" --single-host-defaults --skip-monitoring-stack \
	--initial-dashboard-user admin --initial-dashboard-password 'Admin-pass-1' --dashboard-password-noupdate \
	--skip-pull --allow-fqdn-hostname --no-cleanup-on-failure
sudo podman run -d --name toolbox --net=host --privileged -v /etc/ceph:/etc/ceph --entrypoint sleep "$tool_image" infinity >/dev/null
tbx ceph -s
tbx ceph versions
endstep

step "OSDs on three loop-backed LVs"
loop_osds
wait_for 300 "3 OSDs up" osds_up
wait_for 600 "HEALTH_OK" health_ok || { tbx ceph health detail; exit 1; }
tbx ceph -s
endstep

# three small OSDs: the pools rgw, cephfs and nfs create (the autoscaler grows them) would trip TOO_MANY_PGS
tbx ceph config set global mon_max_pg_per_osd 1000

step "tcmalloc: heap stats and memory autotuning"
# a build with jemalloc or libc answers "tcmalloc not enabled, can't use heap profiler commands"
heap=$(tbx ceph tell osd.0 heap stats)
echo "$heap"
grep -q 'tcmalloc heap stats' <<<"$heap"
grep -q 'MALLOC:' <<<"$heap"
tbx ceph config set osd osd_memory_target_autotune true
# cephadm's autotune (mgr/cephadm/autotune.py) splits ratio x MemTotal, minus a floor per other daemon (4 GiB per mgr,
# two with --single-host-defaults, 1 GiB mon, 128 MiB crash), evenly among the OSDs in its daemon cache. At the default
# ratio 0.7 a 15 GiB runner leaves 549 MiB for each of three OSDs, below osd_memory_target's 896 MiB minimum: the mon
# rejects it ("Unable to set osd_memory_target" in the cephadm log) and nothing is stored, unless an earlier pass that
# saw one OSD left its value. 0.9 leaves about 1.5 GiB (0.77 is the floor there).
grep MemTotal /proc/meminfo
wait_for 300 "cephadm lists 3 running OSDs" osds_in_cache || { tbx ceph orch ps; exit 1; }
before=$(osd_target)
tbx ceph config set mgr mgr/cephadm/autotune_memory_target_ratio 0.9
# autotune runs once per autotune_interval (10 min); 0 makes it due now. Each config set wakes the serve loop.
tbx ceph config set mgr mgr/cephadm/autotune_interval 0
wait_for 180 "cephadm sets a new osd_memory_target for the host" osd_target_new "$before" ||
	{ tbx ceph config dump; tbx ceph log last 30 cephadm; exit 1; }
tbx ceph config rm mgr mgr/cephadm/autotune_interval
tbx ceph config dump | grep osd_memory_target
wait_for 120 "osd.0 runs with that osd_memory_target" osd_target_live || { tbx ceph tell osd.0 config get osd_memory_target; exit 1; }
tbx ceph orch ps --daemon-type osd -f json | jq -c '.[] | {daemon_name, memory_usage, memory_request}' || true
endstep

step "mgr modules: none that cannot run, no MGR_MODULE_ERROR"
tbx ceph mgr module ls -f json >"$work/modules.json"
jq -r '.disabled_modules[] | select(.can_run == false) | "\(.name): \(.error_string)"' "$work/modules.json" | tee "$work/cannot-run.txt"
# modules that cannot run in the upstream image either, each with a reason
unexpected=$(cut -d: -f1 "$work/cannot-run.txt" | grep -vxFf <(sed 's/[[:space:]]*#.*//; /^$/d' "$here/cephadm-cannot-run.txt") || true)
[ -z "$unexpected" ] || { echo "mgr modules that cannot run: $unexpected"; exit 1; }
# not `! cmd`: set -e ignores a negated command
health=$(tbx ceph health detail)
if grep -E 'MGR_MODULE_(ERROR|DEPENDENCY)' <<<"$health"; then echo "mgr module errors in the health"; exit 1; fi
endstep

step "rados bench"
tbx ceph osd pool create bench 8 >/dev/null
tbx ceph osd pool application enable bench rados
tbx rados bench -p bench 10 write --no-cleanup
tbx rados bench -p bench 5 seq
tbx rados -p bench cleanup
tbx ceph config set mon mon_allow_pool_delete true
# the 3-OSD test cluster is close to mon_max_pg_per_osd (TOO_MANY_PGS is a health warning): drop scratch pools
tbx ceph osd pool rm bench bench --yes-i-really-really-mean-it
endstep

step "erasure-coded pool k=2 m=1"
tbx ceph osd erasure-code-profile set ec21 k=2 m=1 crush-failure-domain=osd
tbx ceph osd pool create ecpool 8 8 erasure ec21 >/dev/null
tbx ceph osd pool application enable ecpool rados
tbx ceph osd pool set ecpool allow_ec_overwrites true
head -c 8M /dev/urandom >"$work/ec.in"
sudo podman cp "$work/ec.in" toolbox:/tmp/ec.in
tbx rados -p ecpool put obj /tmp/ec.in
tbx rados -p ecpool get obj /tmp/ec.out
sudo podman cp toolbox:/tmp/ec.out "$work/ec.out"
cmp "$work/ec.in" "$work/ec.out"
tbx ceph osd pool rm ecpool ecpool --yes-i-really-really-mean-it
endstep

step "rbd: krbd map, mkfs.ext4, I/O"
tbx ceph osd pool create rbd 8 >/dev/null
tbx rbd pool init rbd
tbx rbd create rbd/test --size 1G
dev=$(rbdh map rbd/test)
sudo mkfs.ext4 -q "$dev"
sudo mkdir -p /mnt/rbd
sudo mount "$dev" /mnt/rbd
sudo dd if=/dev/urandom of=/mnt/rbd/file bs=1M count=64 conv=fsync status=none
sudo sha256sum /mnt/rbd/file >"$work/rbd.sum"
sudo umount /mnt/rbd
sudo mount "$dev" /mnt/rbd
sudo sha256sum -c "$work/rbd.sum"
sudo umount /mnt/rbd
rbdh unmap "$dev"
endstep

step "cephfs: volume create, kernel mount, I/O"
tbx ceph fs volume create cephfs
wait_for 300 "mds active" mds_active
sudo mkdir -p /mnt/cephfs
# Tentacle's new cephx key type is beyond the host's older mount.ceph, so mount with our image's mount.ceph from a
# container whose mount propagates to the host.
key=$(tbx ceph auth get-key client.admin)
sudo mount --bind /mnt/cephfs /mnt/cephfs
sudo mount --make-shared /mnt/cephfs
wait_for 180 "cephfs mount" mount_cephfs
sudo dd if=/dev/urandom of=/mnt/cephfs/file bs=1M count=64 conv=fsync status=none
sudo sha256sum /mnt/cephfs/file >"$work/cephfs.sum"
sudo umount /mnt/cephfs
mount_cephfs
sudo sha256sum -c "$work/cephfs.sum"
sudo umount /mnt/cephfs
endstep

# Patch 0018: every snapshot create/delete anywhere bumps the global snap seq, and stock MDSes then cow an old_inode on
# the next update of each ancestor, even when no snapshot can reference it. Base inodes (/ and ~mds0) are only pruned
# when stored, which a busy MDS never does: production's root had 122k old_inodes, journaled whole on each update.
# The patch skips a cow when no snapshot of the inode's realm is in range; the snapshot checks guard against a cow it
# skips wrongly (rs2 is taken after the churn, ks1 lives in another subdirectory's realm).
step "cephfs: snapshot churn adds no old_inodes to / (patch 0018), snapshots of / and a subdirectory read back"
c=/mnt/cephfs
old_inodes() { # old_inodes INO: the count in the active MDS's cache; fails if the dump lacks the key
	tbx ceph tell mds.cephfs:0 dump inode "$1" | jq -e 'if has("old_inodes") then .old_inodes | length else error("no old_inodes key") end'
}
setx() { sudo python3 -c 'import os, sys; os.setxattr(sys.argv[1], "user.tag", sys.argv[2].encode())' "$1" "$2"; }
view() { # view DIR: mode, user.tag, listing (without "file", left at / by an earlier step)
	echo "$(sudo stat -c %a "$1") $(sudo python3 -c 'import os, sys; print(os.getxattr(sys.argv[1], "user.tag").decode())' "$1") $(sudo ls "$1" | grep -vx file | paste -sd,)"
}
expect() { # expect WHAT GOT WANT
	echo "$1: $2"
	[ "$2" = "$3" ] || { echo "$1 reads '$2', want '$3'"; exit 1; }
}
check_snaps() { # after a fresh mount (no client cache): the snapshots show the old state, the live tree the new one
	mount_cephfs
	expect "/.snap/rs1" "$(view $c/.snap/rs1) $(sudo cat $c/.snap/rs1/rootfile)" "755 before keep,rootfile,sub v1"
	expect "/.snap/rs2" "$(view $c/.snap/rs2) $(sudo cat $c/.snap/rs2/rootfile)" "755 before keep,rootfile,sub v1"
	expect "/" "$(view $c) $(sudo cat $c/rootfile)" "750 after keep,newdir,rootfile,sub v2"
	expect "keep/.snap/ks1" "$(view $c/keep/.snap/ks1)" "755 kbefore a"
	expect "keep" "$(view $c/keep)" "700 kafter a,b"
	sudo umount $c
}
check_counts() { # check_counts WHEN ROOT_SNAPS: / holds at most one old_inode per live root snapshot (+1 for the
	# stored base); ~mds0 is only printed: its realm is empty so the patch never cows there, but stock does not
	# reproduce growth on it either (0 unpatched), so an assertion would prove nothing
	local r m
	r=$(old_inodes 1) && m=$(old_inodes 256)
	echo "old_inodes $1: / $r, ~mds0 $m"
	[ "$r" -le $(($2 + 1)) ] || { echo "old_inodes on / grew with snapshots no one references ($1)"; exit 1; }
}
mount_cephfs
sudo mkdir $c/sub $c/keep
sudo touch $c/keep/a
sudo chmod 755 $c $c/keep
setx $c/keep kbefore
sudo mkdir $c/keep/.snap/ks1
echo v1 | sudo tee $c/rootfile >/dev/null
setx $c before
sudo mkdir $c/.snap/rs1
# Each mksnap and rmsnap bumps the global seq; each mkdir/rmdir at / (synchronous MDS ops) dirties /, and the rmdir's
# stray also touches ~mds0; mds_dirstat_min_interval 0 lifts the rate limit on those updates. Stock MDSes cow one
# old_inode per dirtying of / after a bump: about 2 per round (~mds0 stayed at 0 unpatched, see ADR 0015).
tbx ceph config set mds mds_dirstat_min_interval 0
n=100
t0=$SECONDS
for ((i = 0; i < n; i++)); do
	sudo mkdir $c/sub/.snap/g$i
	sudo mkdir $c/r$i
	sudo rmdir $c/sub/.snap/g$i
	sudo rmdir $c/r$i
done
echo "$n rounds in $((SECONDS - t0)) s"
# measured right away: / is still dirty in the newest log segment, so no store has pruned it
check_counts "after $n snapshot rounds" 1
tbx ceph config rm mds mds_dirstat_min_interval
# a root snapshot after the churn, then / and keep change
sudo mkdir $c/.snap/rs2
sudo mkdir $c/newdir
echo v2 | sudo tee $c/rootfile >/dev/null
sudo chmod 750 $c
setx $c after
sudo touch $c/keep/b
sudo chmod 700 $c/keep
setx $c/keep kafter
sudo umount $c
check_snaps
check_counts "after the changes" 2
# a takeover replays the journal: the counts and the snapshots must hold on the new active
tbx ceph mds fail cephfs:0
sleep 5
wait_for 300 "mds active after failover" mds_active
wait_for 120 "mds answers dump inode" old_inodes 1
check_counts "after failover" 2
check_snaps
mount_cephfs
sudo rmdir $c/.snap/rs1 $c/.snap/rs2 $c/keep/.snap/ks1 $c/sub $c/newdir
sudo rm -r $c/rootfile $c/keep
sudo chmod 755 $c
sudo python3 -c 'import os, sys; os.removexattr(sys.argv[1], "user.tag")' $c
sudo umount $c
endstep

step "rgw: S3 put/get and a lua script"
tbx ceph orch apply rgw test --placement=1 --port=8080
wait_for 300 "rgw running" daemon_running rgw
wait_for 120 "rgw answering" curl -sf "http://$ip:8080/"
tbx radosgw-admin user create --uid=t --display-name=t --access-key=AKIATEST --secret=SECRETTEST >/dev/null
printf 'RGWDebugLog("lua-hook-ran " .. Request.HTTP.Method)\n' >"$work/hook.lua"
sudo podman cp "$work/hook.lua" toolbox:/tmp/hook.lua
tbx radosgw-admin script put --infile=/tmp/hook.lua --context=preRequest
script=$(tbx radosgw-admin script get --context=preRequest)
grep -q lua-hook-ran <<<"$script"
tbx ceph config set client.rgw debug_rgw 20
python3 - "$ip" <<'PY'
import sys
import boto3

s3 = boto3.client("s3", endpoint_url=f"http://{sys.argv[1]}:8080", aws_access_key_id="AKIATEST",
                  aws_secret_access_key="SECRETTEST", region_name="us-east-1")
s3.create_bucket(Bucket="testbucket")
s3.put_object(Bucket="testbucket", Key="k", Body=b"hello rgw")
assert s3.get_object(Bucket="testbucket", Key="k")["Body"].read() == b"hello rgw"
print("s3 ok")
PY
sleep 5
rgw_log=$(sudo journalctl --no-pager -t radosgw)
grep -q 'Lua INFO: lua-hook-ran' <<<"$rgw_log"
endstep

step "nfs: cluster, export, mount, I/O"
tbx ceph mgr module enable nfs || true
tbx ceph nfs cluster create nfs1 "1 $(hostname)"
wait_for 300 "nfs running" daemon_running nfs
tbx ceph nfs export create cephfs --cluster-id nfs1 --pseudo-path /cephfs --fsname cephfs
sudo mkdir -p /mnt/nfs
mount_nfs() { timeout 30 sudo mount -v -t nfs -o nfsvers=4.1,proto=tcp,retry=0 "$ip:/cephfs" /mnt/nfs 2>&1 | tee -a "$art/nfs-mount.log"; [ "${PIPESTATUS[0]}" = 0 ]; }
# Ganesha picks a new export up through its RADOS watch; if that didn't happen (noted in the log), restart the daemon.
if ! wait_for 30 "nfs live export reload" mount_nfs; then
	echo "NOTE: ganesha did not load the new export live; restarting the nfs service"
	tbx ceph orch restart nfs.nfs1
	sleep 20
	wait_for 300 "nfs running again" daemon_running nfs
fi
wait_for 120 "nfs mount" mount_nfs || { cat "$art/nfs-mount.log"; tbx ceph nfs export ls nfs1 --detailed; tbx ceph nfs cluster info nfs1; false; }
sudo dd if=/dev/urandom of=/mnt/nfs/nfsfile bs=1M count=32 conv=fsync status=none
sudo sha256sum /mnt/nfs/nfsfile >"$work/nfs.sum"
sudo umount /mnt/nfs
mount_nfs
sudo sha256sum -c "$work/nfs.sum"
sudo umount /mnt/nfs
endstep

step "nfs: ganesha-rados-grace exits cleanly"
# Unpatched, the tool returns from main with librados running and its threads race static destruction: on our
# 21.2.2-2 image 0.5 % of runs abort (OpenSSL HMAC/EVP init failures), on upstream's 2.4 % (std::bad_variant_access,
# map::at, SIGSEGV); cephadm's grace-table add/remove fails with it. 1600 dumps in 4 loops (~30 s): an unpatched tool
# passes with p < 1e-3 at the 21.2.2 rate (Tentacle's was not measured).
tbx bash -c 'run() { local i f=0; for ((i = 0; i < 400; i++)); do ganesha-rados-grace --pool .nfs --ns nfs1 dump >/dev/null 2>>/tmp/grace.err || f=$((f + 1)); done; echo "$f"; }
	for j in 1 2 3 4; do run >"/tmp/grace.$j" & done; wait
	f=0; for n in $(cat /tmp/grace.[1-4]); do f=$((f + n)); done
	echo "ganesha-rados-grace dump: $f of 1600 failed"; sort /tmp/grace.err 2>/dev/null | uniq -c | head; [ "$f" = 0 ]'
endstep

step "nfs: cephadm's Monitoring_Port is served, QoS is built in"
# cephadm writes Monitoring_Port (both tracks) and Cqos_Port (21.2) into ganesha.conf. Ganesha warns about other
# parameters and blocks too (5.9: allow_set_io_flusher_fail; FSAL blocks not yet loaded), as upstream's does; only the
# exporter's and QoS' own must be known. Cqos_Port is not: Ganesha 9.16, ours and upstream's, has no cluster QoS.
# The exporter has no other switch: 5.9 builds it with prometheus-cpp, 9.16 needs Enable_Metrics, on by default here.
# the daemon may be restarting (a QoS change reloads it): wait for its container
nfs_container() { sudo podman ps -q --filter name=nfs.nfs1 | head -n1 | grep .; }
nfs_log() { wait_for 120 "nfs container" nfs_container >&2 && sudo podman logs "$(nfs_container)" 2>&1; }
fsid=$(tbx ceph fsid)
sudo sh -c "grep -q 'Monitoring_Port = 9587;' /var/lib/ceph/$fsid/nfs.*/etc/ganesha/ganesha.conf"
nfs_log >"$art/nfs-ganesha.log"
unknown_config() { grep -E 'Unknown (parameter|block) \((Monitoring_[A-Za-z]+|Enable_Metrics|QOS_BLOCK)\)' "$1" || true; }
[ -z "$(unknown_config "$art/nfs-ganesha.log")" ] || { unknown_config "$art/nfs-ganesha.log"; exit 1; }
nfs_metrics() { curl -sf --max-time 10 "http://$ip:9587/metrics" >"$art/nfs-metrics.txt" && grep -q '^# TYPE ' "$art/nfs-metrics.txt"; }
wait_for 60 "ganesha exporter on 9587" nfs_metrics || { ss -ltnp | grep -E ':(2049|9587|31311)\b' || true; tail -n 40 "$art/nfs-ganesha.log"; false; }
# the exporter has counted the RPCs of the I/O above
awk '$1 ~ /(^|_)rpcs_received_total/ { n += $NF } END { exit !(n > 0) }' "$art/nfs-metrics.txt"
if tbx ceph --version | grep -q 'ceph version 21\.'; then
	# the QOS_BLOCKs of the cluster and of an export are ENABLE_QOS code, as in upstream's image: without it Ganesha rejects the block
	tbx ceph nfs cluster qos enable bandwidth_control nfs1 PerShare --max_export_write_bw 100MB --max_export_read_bw 100MB
	tbx ceph nfs export qos enable bandwidth_control nfs1 /cephfs --max_export_write_bw 100MB --max_export_read_bw 100MB
	tbx ceph nfs export qos get nfs1 /cephfs
	wait_for 120 "nfs mount with QoS" mount_nfs
	sudo dd if=/dev/urandom of=/mnt/nfs/qosfile bs=1M count=8 conv=fsync status=none
	sudo sha256sum /mnt/nfs/qosfile >"$work/qos.sum"
	sudo umount /mnt/nfs
	mount_nfs
	sudo sha256sum -c "$work/qos.sum"
	sudo umount /mnt/nfs
	nfs_log >"$art/nfs-ganesha-qos.log"
	[ -z "$(unknown_config "$art/nfs-ganesha-qos.log")" ] || { unknown_config "$art/nfs-ganesha-qos.log"; exit 1; }
fi
endstep

step "nfs: service map and cephadm's stray check (mgr failover)"
stray_check_now
endstep

# the daemons start; replication between two clusters is not tested
step "rbd-mirror and cephfs-mirror"
tbx ceph orch apply rbd-mirror --placement=1
tbx ceph orch apply cephfs-mirror --placement=1
wait_for 300 "rbd-mirror running" daemon_running rbd-mirror
wait_for 300 "cephfs-mirror running" daemon_running cephfs-mirror
endstep

step "ceph-exporter metrics"
tbx ceph orch apply ceph-exporter
wait_for 60 "exporter" exporter_up
endstep

step "dashboard serves the Angular UI on 8443"
dashboard_ui() {
	local ui js
	ui=$(curl -sk --max-time 10 https://127.0.0.1:8443/) || return 1
	grep -q '<title>Ceph</title>' <<<"$ui" || return 1
	# the Angular app: its root element and a main bundle, which must be served
	js=$(grep -oE 'src="main[^"]*\.js"' <<<"$ui" | head -n1 | sed 's/^src="//; s/"$//')
	grep -q '<cd-root' <<<"$ui" || return 1
	[ -n "$js" ] || return 1
	[ "$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' "https://127.0.0.1:8443/$js")" = 200 ]
}
wait_for 120 "dashboard UI" dashboard_ui || { curl -sik --max-time 20 https://127.0.0.1:8443/ 2>&1 | head -c 3000; tbx ceph mgr services; false; }
endstep

step "dashboard REST API: auth, health, hosts, OSDs, NVMe-oF module"
printf 'Api-test-pass-1' >"$work/apipw"
sudo podman cp "$work/apipw" toolbox:/tmp/apipw
tbx ceph dashboard ac-user-create apitest -i /tmp/apipw administrator
api() { # api PATH: the body of a 200; the endpoints differ in the API version they accept
	local v code
	for v in 1.0 1.1 1.2 1.3; do
		code=$(curl -sk --max-time 60 -o "$work/api.out" -w '%{http_code}' -H "Accept: application/vnd.ceph.api.v$v+json" \
			-H "Authorization: Bearer $token" "https://127.0.0.1:8443$1")
		[ "$code" != 200 ] || { cat "$work/api.out"; return 0; }
		case $code in 406 | 415) ;; *) break ;; esac
	done
	echo "GET $1 -> $code: $(head -c 600 "$work/api.out")" >&2
	return 1
}
login() {
	token=$(curl -sk --max-time 30 -H 'Accept: application/vnd.ceph.api.v1.0+json' -H 'Content-Type: application/json' \
		-d '{"username":"apitest","password":"Api-test-pass-1"}' https://127.0.0.1:8443/api/auth | jq -er .token)
}
wait_for 120 "dashboard login" login || { curl -sik --max-time 30 -d '{}' -H 'Content-Type: application/json' https://127.0.0.1:8443/api/auth; false; }
api /api/health/full >"$work/api-health.json"
jq -e '(.health.status | test("^HEALTH_")) and (["osd_map", "pools", "mon_status"] - keys == [])' "$work/api-health.json" >/dev/null
api /api/host >"$work/api-host.json"
jq -e --arg h "$(hostname)" 'any(.[]; .hostname == $h)' "$work/api-host.json" >/dev/null || { cat "$work/api-host.json"; exit 1; }
api /api/osd >"$work/api-osd.json"
nosd=$(tbx ceph osd stat -f json | jq .num_osds)
jq -e --argjson n "$nosd" 'length == $n and all(.[]; .up == 1)' "$work/api-osd.json" >/dev/null || { cat "$work/api-osd.json"; exit 1; }
# The NVMe-oF controllers register only if the grpc client imports (grpcio in the mgr env): a missing module leaves
# the routes unregistered (404). No gateway is deployed, so the gateway query itself may fail, but not for that.
api /api/nvmeof/gateway/group >"$work/api-nvmeof-group.json"
code=$(curl -sk --max-time 60 -o "$work/api-nvmeof.out" -w '%{http_code}' -H 'Accept: application/vnd.ceph.api.v1.0+json' \
	-H "Authorization: Bearer $token" https://127.0.0.1:8443/api/nvmeof/gateway)
echo "GET /api/nvmeof/gateway -> $code: $(head -c 600 "$work/api-nvmeof.out")"
[ "$code" != 404 ]
if grep -Eiq 'ImportError|ModuleNotFound|No module named' "$work/api-nvmeof.out"; then
	echo "NVMe-oF dashboard API fails on a missing module"
	exit 1
fi
endstep

step "encrypted OSD (OSD spec encrypted: true) on a fourth loop-backed LV"
sudo truncate -s 12G /mnt/osd4.img
dev=$(sudo losetup -f --show /mnt/osd4.img)
sudo pvcreate "$dev" >/dev/null
sudo vgcreate vg4 "$dev" >/dev/null
sudo lvcreate -l 100%FREE -n lv vg4 >/dev/null
cat >"$work/osd-enc.yaml" <<EOF
service_type: osd
service_id: enc
placement:
  hosts:
    - $(hostname)
spec:
  data_devices:
    paths:
      - /dev/vg4/lv
  encrypted: true
EOF
sudo podman cp "$work/osd-enc.yaml" toolbox:/tmp/osd-enc.yaml
tbx ceph orch apply -i /tmp/osd-enc.yaml
osds_4_up() { [ "$(tbx ceph osd stat -f json | jq .num_up_osds)" = 4 ]; }
wait_for 600 "4 OSDs up" osds_4_up || { tbx ceph orch ls osd; tbx ceph orch ps --daemon-type osd; tbx ceph log last 30 cephadm; false; }
tags=$(sudo lvs --noheadings -o lv_tags /dev/vg4/lv)
echo "lv tags: $tags"
grep -q 'ceph.encrypted=1' <<<"$tags"
eid=$(grep -o 'ceph.osd_id=[0-9]*' <<<"$tags" | cut -d= -f2)
echo "encrypted OSD: osd.$eid"
# the dm-crypt mapping sits on the LV
lsblk -ln -o NAME,TYPE /dev/vg4/lv | tee "$work/lsblk-enc.txt"
grep -qw crypt "$work/lsblk-enc.txt"
tbx ceph osd metadata "$eid" -f json | jq -r '"\(.osd_objectstore) \(.devices) \(.bluestore_bdev_devices)"'
# I/O: the OSD's own write benchmark, and objects of a new pool land on it
tbx ceph tell "osd.$eid" bench 33554432 1048576 | tee "$work/enc-bench.json"
jq -e '.bytes_per_sec > 0' "$work/enc-bench.json" >/dev/null
tbx ceph osd pool create encio 16 >/dev/null
tbx ceph osd pool application enable encio rados
pid=$(tbx ceph osd pool ls detail -f json | jq '.[] | select(.pool_name == "encio") | .pool_id')
head -c 4M /dev/urandom >"$work/enc.in"
sudo podman cp "$work/enc.in" toolbox:/tmp/enc.in
for i in $(seq 1 20); do tbx rados -p encio put "o$i" /tmp/enc.in; done
on_enc() { [ "$(tbx ceph pg ls-by-osd "$eid" -f json | jq --arg p "$pid." '[.pg_stats[] | select(.pgid | startswith($p))] | length')" -gt 0 ]; }
wait_for 120 "encio PGs on osd.$eid" on_enc || { tbx ceph pg ls-by-osd "$eid"; false; }
tbx rados -p encio get o7 /tmp/enc.out
sudo podman cp toolbox:/tmp/enc.out "$work/enc.out"
cmp "$work/enc.in" "$work/enc.out"
tbx ceph osd pool rm encio encio --yes-i-really-really-mean-it
# PGs rebalance onto the new OSD; the cluster must settle with all PGs active+clean and healthy
allowed=${ALLOWED_WARNINGS-}
pgs_clean() { tbx ceph pg stat -f json | jq -e '.pg_summary | .num_pgs == ([.num_pg_by_state[] | select(.name == "active+clean") | .num] | add)'; }
wait_for 900 "all PGs active+clean" pgs_clean || { tbx ceph -s; tbx ceph pg dump_stuck; false; }
wait_for 300 "healthy (allowed: ${allowed:-none})" health_ok_allowed || { tbx ceph health detail; exit 1; }
tbx ceph osd tree
endstep

if [ "${SKIP_ISCSI:-}" != 1 ]; then
	step "iscsi: gateway, target, iscsiadm login, I/O"
	"$here/cephadm-iscsi.sh" "$ip" "$work"
	endstep
else
	echo "SKIP_ISCSI=1: iSCSI not exercised"
fi

step "libstoragemgmt: lsmd and the simulator plugin"
sudo podman run --rm --entrypoint /bin/bash "$tool_image" -c '(lsmd -d >/dev/null 2>&1 &); sleep 2; lsmcli -u sim:// list --type systems | grep -q sim-01'
endstep

step "disk locate LED: lsmcli cannot do it, so cephadm's command ends in a blinker container"
# What the mgr runs on the host is `cephadm shell --fsid FSID -- COMMAND` (blink_device_light); do the same with the
# command its template renders. The loop devices have no LED control, so lsmcli refuses and device-light falls back.
# The blinker names its disk by a /dev/disk/by-id link, which loop devices lack: make one (what virtio disks have).
fsid=$(tbx ceph fsid)
tbx /usr/libexec/ceph-nix/device-light install
tpl=$(tbx ceph config-key get mgr/cephadm/blink_device_light_cmd)
echo "template: $tpl"
rendered=$(tbx python3 -c 'import sys, jinja2; print(jinja2.Template(sys.argv[1]).render(on=True, ident_fault="ident", dev="sdb", path="/dev/sdb"))' "$tpl")
[ "$rendered" = "/usr/libexec/ceph-nix/device-light on ident '/dev/sdb'" ] || { echo "unexpected rendering: $rendered"; exit 1; }
# a device without a by-path link (the mgr's DeviceLightLoc has path='') renders as the bare kernel name
rendered=$(tbx python3 -c 'import sys, jinja2; print(jinja2.Template(sys.argv[1]).render(on=False, ident_fault="ident", dev="sdb", path=""))' "$tpl")
[ "$rendered" = "/usr/libexec/ceph-nix/device-light off ident 'sdb'" ] || { echo "unexpected rendering: $rendered"; exit 1; }
mkloop() { # mkloop NAME: a loop device on /mnt/NAME.img
	sudo truncate -s 256M "/mnt/$1.img"
	sudo losetup -f --show "/mnt/$1.img"
}
byid=/dev/disk/by-id
sudo mkdir -p "$byid"
bdev=$(mkloop blink)
bname=${bdev#/dev/}
bdev2=$(mkloop blink2)
bname2=${bdev2#/dev/}
idlink=$byid/virtio-BLINKTEST
sudo ln -sfn "../../$bname" "$idlink"
sudo ln -sfn "../../$bname2" "$byid/virtio-BLINKTEST2"
light() { sudo "$work/cephadm" --image "$tool_image" shell --fsid "$fsid" -- /usr/libexec/ceph-nix/device-light "$@" </dev/null; }
# cephadm shell's own /dev has the device nodes but no udev links (podman's privileged /dev is synthetic): device-light
# mounts the host's devtmpfs for those. Show what the shell sees, for the log.
sudo "$work/cephadm" --image "$tool_image" shell --fsid "$fsid" -- bash -c "ls -d /dev/disk /sys/class/block/$bname; ls -l $idlink" </dev/null || true
# running blinker containers for a disk (cephadm names them ceph-FSID-container-blink-ID-UNIQUE-HOST); $1 is the
# by-id name, lowercased, non-alphanumerics as - (device-light's service id)
nblink() { sudo podman ps -q --filter "name=container-blink-$1-" | wc -l; }
blinkers_are() { [ "$(nblink virtio-blinktest)" = "$1" ]; }
all_blinkers() { sudo podman ps -q --filter name=container-blink- | wc -l; }
some_blinker() { [ "$(all_blinkers)" -ge 1 ]; }
no_blinker() { [ "$(all_blinkers)" = 0 ]; }
reads() { awk '{print $1}' "/sys/block/$1/stat"; }
# blinking reads ~15k/s; stray reads (udev, device scans) are a handful
reads_rise() { # reads_rise DISK: bursts within 4 s
	local a b
	a=$(reads "$1")
	sleep 4
	b=$(reads "$1")
	[ $((b - a)) -gt 1000 ]
}
reads_quiet() { # reads_quiet DISK: no bursts within 5 s
	local a b
	a=$(reads "$1")
	sleep 5
	b=$(reads "$1")
	echo "reads of $1: $a -> $b"
	[ $((b - a)) -lt 1000 ]
}
# with nothing to list, ceph prints "No services reported" / "No daemons reported" instead of JSON
count_json() { jq length 2>/dev/null || echo 0; }
services() { tbx ceph orch ls container -f json | count_json; }
services_are() { [ "$(services)" = "$1" ]; }
# the blinker specs in cephadm's store (not the ones marked deleted): service ids, or a variable of their environment
live_sids() { tbx ceph config-key dump mgr/cephadm/spec.container.blink- | jq -r '.[] | fromjson | select(.deleted == null) | .spec.service_id'; }
live_env() { tbx ceph config-key dump mgr/cephadm/spec.container.blink- | jq -r --arg n "$1" '.[] | fromjson | select(.deleted == null) | .spec.spec.envs[] | select(startswith($n + "="))' | cut -d= -f2-; }
one_blinker_settled() { blinkers_are 1 && services_are 1 && [ "$(tbx ceph orch ps --daemon-type container -f json | count_json)" = 1 ]; }

# device-light mounts the host's devtmpfs in a private mount namespace: the host must see no new devtmpfs mount
devtmpfs_mounts() { grep -c devtmpfs /proc/self/mountinfo || true; }
mounts_before=$(devtmpfs_mounts)

# E2: on, the disk's by-id name in the spec, replaced by a second on, off
blinkers_are 0
light on fault "$bdev" && { echo "fault light must not fall back"; exit 1; }
[ "$(services)" = 0 ]
light on ident "$bdev"
wait_for 180 "blinker running" blinkers_are 1
[ "$(live_env BLINK_ID)" = virtio-BLINKTEST ] || { echo "BLINK_ID: $(live_env BLINK_ID)"; exit 1; }
reads_rise "$bname"
first=$(live_sids)
light on ident "$idlink" # the by-id link itself as TARGET
wait_for 180 "replaced by a new blinker" one_blinker_settled || { tbx ceph orch ls container; exit 1; }
[ "$(live_sids)" != "$first" ] || { echo "the blinker was not replaced: $first"; exit 1; }
reads_rise "$bname"
light off ident "$bdev"
wait_for 180 "blinker gone" blinkers_are 0
# The listing lags the container: `orch rm` only marks the spec deleted; the serve loop removes the daemon, and purges
# the spec in a later pass, once no daemon is left (serve.py _purge_deleted_services).
wait_for 120 "no container service" services_are 0 || { tbx ceph orch ls container; exit 1; }
reads_quiet "$bname"
light off ident "$bdev"

# E3: the time bound: the reads stop at BLINK_UNTIL, the container keeps running (an exit would be restarted by
# systemd and end as a failed daemon)
light on ident "$bdev" --minutes 1
wait_for 180 "blinker running" blinkers_are 1
until_epoch=$(live_env BLINK_UNTIL)
reads_rise "$bname"
while [ "$(date +%s)" -lt $((until_epoch + 15)) ]; do sleep 5; done
reads_quiet "$bname"
sleep 20
blinkers_are 1
[ "$(tbx ceph orch ps --daemon-type container -f json | jq -r '.[0].status_desc')" = running ]
if tbx ceph health detail -f json | jq -e '.checks.CEPHADM_FAILED_DAEMON' >/dev/null; then
	echo "the blinker ended as a failed daemon"
	exit 1
fi
light off ident "$bdev"
wait_for 180 "blinker gone" blinkers_are 0
wait_for 120 "no container service" services_are 0

# E4: the disk gets another kernel name while blinking: the reads follow the by-id link; off still finds the blinker
# with the argument it was started with
light on ident "$bdev"
wait_for 180 "blinker running" blinkers_are 1
reads_rise "$bname"
sudo ln -sfn "../../$bname2" "$idlink"
wait_for 60 "reads follow the link to $bname2" reads_rise "$bname2"
light off ident "$bdev"
wait_for 180 "blinker gone" blinkers_are 0
wait_for 120 "no container service" services_are 0
sudo ln -sfn "../../$bname" "$idlink"

# E5: off without a usable ceph CLI must fail loudly, name the way out, and leave the blinker alone
light on ident "$bdev"
wait_for 180 "blinker running" blinkers_are 1
rc=0
out=$(sudo "$work/cephadm" --image "$tool_image" shell --fsid "$fsid" -e CEPH_ARGS='--id nope' -- /usr/libexec/ceph-nix/device-light off ident "$bdev" </dev/null 2>&1) || rc=$?
echo "$out"
[ "$rc" != 0 ] || { echo "off without a ceph keyring succeeded"; exit 1; }
grep -q 'off --all' <<<"$out"
blinkers_are 1
light off ident "$bdev"
wait_for 180 "blinker gone" blinkers_are 0
wait_for 120 "no container service" services_are 0

# E6: off --all removes every blinker of the host in one call, and has nothing to do the second time
light on ident "$bdev"
light on ident "$bdev2"
wait_for 180 "two blinkers running" bash -c "[ \"\$(sudo podman ps -q --filter name=container-blink- | wc -l)\" = 2 ]"
light off --all
wait_for 180 "all blinkers gone" no_blinker
wait_for 120 "no container service" services_are 0 || { tbx ceph orch ls container; exit 1; }
light off --all

# The mgr's own dispatch (ssh to the host, rendered template), for a device the mgr knows with a location. The mgr
# only knows disks with a device id: here the runner's NVMe disk, which has no activity LED, so device-light refuses it
# (checked first). The dispatch itself (mgr -> ssh -> cephadm shell -> rendered template -> blinker) is tested with
# that devid and a command that names the loop device's by-id link instead of the NVMe disk.
devid=$(tbx ceph device ls -f json | jq -r '[.[] | select((.location | length) > 0)][0].devid // empty')
nvme=$(tbx ceph device ls -f json | jq -r '[.[].location[]? | select(.dev | startswith("nvme"))][0].dev // empty')
if [ -n "$nvme" ]; then
	rc=0
	out=$(light on ident "/dev/$nvme" 2>&1) || rc=$?
	echo "$out"
	[ "$rc" != 0 ] && grep -q 'NVMe' <<<"$out" || { echo "NVMe disk $nvme: expected the refusal"; exit 1; }
fi
dispatch_failed() { # dispatch_failed on|off: the mgr's error, then the same command by hand for device-light's message
	local loc
	echo "::error::the mgr's dispatch of device light $1 failed"
	tbx ceph log last 20 cephadm || true
	loc=$(tbx ceph device ls -f json | jq -c --arg d "$devid" '.[] | select(.devid == $d) | .location[0]')
	echo "location: $loc"
	light "$1" ident "$(jq -r 'if (.path // "") != "" then .path else .dev end' <<<"$loc")" || true
	exit 1
}
if [ -n "$devid" ]; then
	# the mgr reads the global key first and the per-host one only when that is unset (template.py), so replace the global
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "/usr/libexec/ceph-nix/device-light {{ 'on' if on else 'off' }} {{ ident_fault }} '$idlink'"
	# the orchestrator prints the blink command's result (a failure is an error with its stderr: patch 0014, E1 below)
	echo "ceph device light on $devid"
	out=$(tbx ceph device light on "$devid")
	echo "$out"
	grep -q 'Set ident light' <<<"$out" || dispatch_failed on
	wait_for 120 "mgr-dispatched blinker" some_blinker || dispatch_failed on
	out=$(tbx ceph device light off "$devid")
	echo "$out"
	grep -q 'Set ident light' <<<"$out" || dispatch_failed off
	wait_for 180 "mgr-dispatched blinker gone" no_blinker || dispatch_failed off

	# E1: a failing blink command must fail `device light` (upstream prints "None" and exits 0), with the command's
	# stderr, and the set of lit devices must tell the truth
	working=$(tbx ceph config-key get mgr/cephadm/blink_device_light_cmd)
	lit() { tbx ceph device ls-lights -f json | jq -r '[.ident[]?, .fault[]?] | .[]' | grep -qxF "$devid"; }
	ident_on_check() { tbx ceph health detail -f json | jq -e '.checks.DEVICE_IDENT_ON' >/dev/null; }
	ident_on_cleared() { ! ident_on_check; }
	# light on raises DEVICE_IDENT_ON before it calls the blinker and clears it again when that fails; the mgr hands
	# health checks to the mon asynchronously, so the check is transient for about a second. Wait, do not sample once.
	wait_for 60 "DEVICE_IDENT_ON cleared after the preceding off" ident_on_cleared
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "sh -c 'echo boom >&2; exit 3'"
	rc=0
	out=$(tbx ceph device light on "$devid" 2>&1) || rc=$?
	echo "E1 light on with a failing command: exit $rc: $out"
	[ "$rc" != 0 ] || { echo "E1: device light on succeeded though the blink command failed"; exit 1; }
	grep -q boom <<<"$out" || { echo "E1: the command's stderr is not in the error"; exit 1; }
	! lit || { echo "E1: a failed light on left the device in ls-lights"; exit 1; }
	wait_for 60 "DEVICE_IDENT_ON cleared after the failed on" ident_on_cleared || { echo "E1: a failed light on left DEVICE_IDENT_ON raised"; exit 1; }
	# on works, then a failing off keeps the device lit; --force clears it
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "$working"
	out=$(tbx ceph device light on "$devid")
	grep -q 'Set ident light' <<<"$out" || dispatch_failed on
	lit
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "sh -c 'echo boom >&2; exit 3'"
	rc=0
	out=$(tbx ceph device light off "$devid" 2>&1) || rc=$?
	echo "E1 light off with a failing command: exit $rc: $out"
	[ "$rc" != 0 ] || { echo "E1: device light off succeeded though the blink command failed"; exit 1; }
	lit || { echo "E1: a failed light off cleared the device"; exit 1; }
	rc=0
	out=$(tbx ceph device light off "$devid" --force 2>&1) || rc=$?
	echo "E1 light off --force: exit $rc: $out"
	! lit || { echo "E1: --force did not clear the device"; exit 1; }
	# the blinker is still running: a real off removes it
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "$working"
	tbx ceph device light off "$devid" >/dev/null
	wait_for 180 "blinker gone after the real off" no_blinker || dispatch_failed off
	tbx ceph config-key set mgr/cephadm/blink_device_light_cmd "$tpl"
else
	tbx ceph device ls
	echo "no device with a location: the mgr's dispatch cannot be tested"
	exit 1
fi
[ "$(devtmpfs_mounts)" = "$mounts_before" ] || { echo "devtmpfs mounts of the host: $mounts_before before, $(devtmpfs_mounts) after"; grep devtmpfs /proc/self/mountinfo; exit 1; }
sudo rm -f "$idlink" "$byid/virtio-BLINKTEST2"
sudo losetup -d "$bdev" "$bdev2"
endstep

# Last: the RGW export is the least exercised NFS path, and a failure here must not hide the other checks.
step "nfs: RGW export (FSAL_RGW), mount, I/O, seen through S3"
python3 - "$ip" <<'PY'
import sys
import boto3

s3 = boto3.client("s3", endpoint_url=f"http://{sys.argv[1]}:8080", aws_access_key_id="AKIATEST",
                  aws_secret_access_key="SECRETTEST", region_name="us-east-1")
s3.create_bucket(Bucket="nfsbucket")
PY
# the export's user is the bucket's owner (t)
tbx ceph nfs export create rgw --cluster-id nfs1 --pseudo-path /rgw --bucket nfsbucket
sudo mkdir -p /mnt/nfsrgw
# the timeout runs inside sudo and no pipe waits on mount: a mount stuck on a dead Ganesha must not hang the job
mount_nfs_rgw() { sudo timeout -k 5 30 mount -v -t nfs -o nfsvers=4.1,proto=tcp,retry=0 "$ip:/rgw" /mnt/nfsrgw >>"$art/nfs-rgw-mount.log" 2>&1; }
if ! wait_for 30 "nfs live rgw export reload" mount_nfs_rgw; then
	echo "NOTE: ganesha did not load the new export live; restarting the nfs service"
	tbx ceph orch restart nfs.nfs1
	sleep 20
	wait_for 300 "nfs running again" daemon_running nfs
fi
wait_for 120 "nfs rgw mount" mount_nfs_rgw || {
	cat "$art/nfs-rgw-mount.log"
	tbx ceph nfs export ls nfs1 --detailed
	sudo podman logs "$(sudo podman ps -q --filter name=nfs.nfs1 | head -n1)" 2>&1 | tail -n 60 || true
	false
}
# small: upstream Tentacle (Ganesha 5.9) fails an 8M write through FSAL_RGW with EIO
head -c 4096 /dev/urandom >"$work/nfsrgw.in"
sudo timeout -k 5 120 cp "$work/nfsrgw.in" /mnt/nfsrgw/rgwfile
sudo umount /mnt/nfsrgw
want=$(md5sum <"$work/nfsrgw.in" | cut -d' ' -f1)
mount_nfs_rgw
got=$(sudo timeout -k 5 120 md5sum /mnt/nfsrgw/rgwfile | cut -d' ' -f1)
sudo umount /mnt/nfsrgw
[ "$got" = "$want" ] || { echo "md5 through NFS: $got, want $want"; exit 1; }
# and the file is an object in the bucket
python3 - "$ip" "$want" <<'PY'
import hashlib
import sys
import boto3

s3 = boto3.client("s3", endpoint_url=f"http://{sys.argv[1]}:8080", aws_access_key_id="AKIATEST",
                  aws_secret_access_key="SECRETTEST", region_name="us-east-1")
body = s3.get_object(Bucket="nfsbucket", Key="rgwfile")["Body"].read()
assert hashlib.md5(body).hexdigest() == sys.argv[2], "S3 object differs from what was written through NFS"
print("nfs-rgw ok")
PY
endstep

step "final health"
allowed=${ALLOWED_WARNINGS-}
wait_for 300 "healthy (allowed: ${allowed:-none})" health_ok_allowed || { tbx ceph health detail; exit 1; }
endstep
echo "RESULT cephadm -> OK"
