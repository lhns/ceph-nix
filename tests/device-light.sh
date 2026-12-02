#!/usr/bin/env bash
# /usr/libexec/ceph-nix/device-light and blink-disk, inside the image, with a fake lsmcli and a fake ceph.
#   device-light.sh IMAGE          (docker or podman as $ENGINE, default podman; add sudo yourself; needs sudo for losetup)
# The disks are real loop devices passed into the container under the names of the cases (/dev/sdy, /dev/dm-9, ...);
# /dev/disk/by-id and /sys/class/block are stand-ins made here (BYID_DIR, SYS_BLOCK). The fake ceph keeps the
# blinkers' specs as files, in the layout of cephadm's mon store.
set -Eeuo pipefail
image=$1
engine=${ENGINE:-podman}
tmp=$(mktemp -d)
loops=()
cleanup() {
	local l
	$engine rm -f blk-b >/dev/null 2>&1 || true
	for l in "${loops[@]}"; do sudo losetup -d "$l" || true; done
	rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$tmp/bin" "$tmp/store" "$tmp/byid" "$tmp/links" "$tmp/sys" "$tmp/bbyid"

# lsmcli: behaviour from $FAKE_LSM: ok | nosupport | denied | missing-plugin | badpath
cat >"$tmp/bin/lsmcli" <<'SH'
#!/usr/bin/env bash
echo "lsmcli $*" >>"$CALLS"
case $FAKE_LSM in
ok) exit 0 ;;
nosupport) echo "NO_SUPPORT: Disk LED control is not supported on this disk " >&2; exit 4 ;;
missing-plugin) echo "PLUGIN_NOT_EXIST: no LED plugin " >&2; exit 4 ;;
denied) echo "PERMISSION_DENIED: root needed " >&2; exit 13 ;;
badpath) echo "INVALID_ARGUMENT: disk path is not a block device " >&2; exit 4 ;;
esac
SH
# ceph: records the calls; $FAKE_CEPH=down (no keyring: every call fails) or hang. The blinkers' specs live as files in
# $STORE, applied and removed by orch apply and rm, and `config-key dump` lists them like the mon store does (values
# are JSON strings). Orch commands hang with FAKE_ORCH=queued, as they do when run from within the mgr's own command
# (they still take effect).
cat >"$tmp/bin/ceph" <<'SH'
#!/usr/bin/env bash
echo "ceph $*" >>"$CALLS"
case ${FAKE_CEPH:-} in
down) echo "[errno 13] RADOS permission denied (error connecting to the cluster)" >&2; exit 1 ;;
hang) exec sleep 60 ;;
esac
case "$*" in
"config-key get mgr/cephadm/inventory") echo '{"node1": {"hostname": "node1"}}' ;;
"config-key dump mgr/cephadm/spec.container.blink-")
	for f in "$STORE"/*; do
		[ -e "$f" ] || continue
		jq -nc --arg k "mgr/cephadm/spec.container.${f##*/}" --rawfile v "$f" '{($k): $v}'
	done | jq -sc 'add // {}'
	;;
"config-key set "*) ;;
"orch apply -i "*) jq -c '{spec: ., created: "2026-01-01T00:00:00.000000Z"}' "${@: -1}" >"$STORE/$(jq -r .service_id "${@: -1}")" ;;
"orch rm container."*) rm -f "$STORE/${3#container.}" ;;
"orch "*) exit 22 ;;
*) exit 2 ;;
esac
case "$*" in
"orch "*) [ "${FAKE_ORCH:-}" != queued ] || { sleep 30 & wait; } ;;
esac
SH
chmod +x "$tmp/bin/"*
chmod a+rx "$tmp" "$tmp/bin"

# --- the disks -------------------------------------------------------------------------------------------------
mkloop() { # mkloop NAME: a loop device that will appear as /dev/NAME in the container
	local f l
	f=$tmp/disk.$1
	truncate -s 8M "$f"
	l=$(sudo losetup -f --show "$f")
	loops+=("$l")
	devargs+=(--device "$l:/dev/$1")
}
devargs=()
# sdy: plain disk, ata and wwn links; sdy1: its partition; dm-8: an LV on that partition
# sdz: plain disk, wwn link only; dm-7: a stack over sdy and sdz
# sdp, sdq: the legs of the multipath map dm-9 (wwn and dm-uuid-mpath links)
# sdw: no by-id link; nvme9n1: NVMe
for n in sdy sdy1 sdz sdw sdp sdq dm-7 dm-8 dm-9 nvme9n1; do mkloop "$n"; done
byid=$tmp/byid
ln -s /dev/sdy "$byid/ata-TEST_Y"
ln -s /dev/sdy "$byid/wwn-0x5000y"
ln -s /dev/sdy1 "$byid/ata-TEST_Y-part1"
ln -s /dev/sdz "$byid/wwn-0x5000z"
ln -s /dev/sdz "$byid/dm-name-notmine"
ln -s /dev/dm-9 "$byid/wwn-0x600mp"
ln -s /dev/dm-9 "$byid/dm-uuid-mpath-3600mp"
ln -s /dev/dm-9 "$byid/dm-name-mpatha"
ln -s /dev/dm-8 "$byid/dm-uuid-LVM-lv8"
ln -s /dev/sdy "$tmp/links/pci-0000:00:1f.2-ata-1"
ln -s /dev/dm-9 "$tmp/links/mapper-mpatha"
sys=$tmp/sys
mkdir -p "$sys/sdy/sdy1" "$sys/dm-7/dm" "$sys/dm-7/slaves" "$sys/dm-8/dm" "$sys/dm-8/slaves" "$sys/dm-9/dm" "$sys/dm-9/slaves"
touch "$sys/sdy/sdy1/partition"
ln -s sdy/sdy1 "$sys/sdy1"
echo LVM-lv7 >"$sys/dm-7/dm/uuid"
touch "$sys/dm-7/slaves/sdy" "$sys/dm-7/slaves/sdz"
echo LVM-lv8 >"$sys/dm-8/dm/uuid"
touch "$sys/dm-8/slaves/sdy1"
echo mpath-3600mp >"$sys/dm-9/dm/uuid"
touch "$sys/dm-9/slaves/sdp" "$sys/dm-9/slaves/sdq"
for leg in sdp sdq; do
	mkdir -p "$sys/$leg/holders"
	touch "$sys/$leg/holders/dm-9"
done

# --- the harness ------------------------------------------------------------------------------------------------
fails=0
# run NAME FAKE_LSM EXPECT_RC ARGS... ; leaves the calls in $tmp/calls and the output in $tmp/out
run() {
	local name=$1 lsm=$2 want=$3 rc=0
	shift 3
	: >"$tmp/calls"
	# shellcheck disable=SC2086
	$engine run --rm -v "$tmp:/t" "${devargs[@]}" -e CALLS=/t/calls -e STORE=/t/store -e FAKE_LSM="$lsm" \
		-e FAKE_ORCH="${FAKE_ORCH:-}" -e FAKE_CEPH="${FAKE_CEPH:-}" -e ORCH_WAIT=3 -e CEPH_WAIT=3 \
		-e BYID_DIR=/t/byid -e SYS_BLOCK=/t/sys \
		-e CONTAINER_IMAGE=img:1 -e NODE_NAME=node1 -e PATH=/t/bin:/usr/bin \
		--entrypoint /usr/libexec/ceph-nix/device-light "$image" "$@" >"$tmp/out" 2>&1 || rc=$?
	if [ "$rc" != "$want" ]; then
		echo "FAIL $name: exit $rc, want $want"
		cat "$tmp/out"
		fails=$((fails + 1))
		return
	fi
	echo "ok   $name (exit $rc)"
}
has() { grep -q -- "$1" "$tmp/calls"; }
check() { # check DESCRIPTION CONDITION...
	local d=$1
	shift
	"$@" >/dev/null || {
		echo "FAIL $d"
		cat "$tmp/calls" "$tmp/out"
		fails=$((fails + 1))
	}
}
no_ceph() { ! has '^ceph '; }
no_orch() { ! has '^ceph orch'; }
no_lsmcli() { ! has '^lsmcli'; }
reset() { rm -f "$tmp"/store/*; }
live() { # service ids of the stored specs not marked deleted
	local f
	for f in "$tmp"/store/*; do
		[ -e "$f" ] && jq -r 'select(.deleted == null) | .spec.service_id' "$f"
	done
	return 0
}
one_live() { [ "$(live | wc -l)" = 1 ]; }
none_live() { [ -z "$(live)" ]; }
envval() { # envval SERVICE_ID NAME
	jq -r --arg n "$2" '.spec.spec.envs[] | select(startswith($n + "=")) | .[($n | length) + 1:]' "$tmp/store/$1"
}
live_env_is() { one_live && [ "$(envval "$(live)" "$1")" = "$2" ]; }
until_in() { # until_in MINUTES: BLINK_UNTIL of the live spec is MINUTES from now, within a minute
	local u
	u=$(envval "$(live)" BLINK_UNTIL)
	[ $((u - $(date +%s) - $1 * 60)) -gt -60 ] && [ $((u - $(date +%s) - $1 * 60)) -lt 60 ]
}
seed() { # seed SERVICE_ID HOST DELETED(0|1) ENV...: a blinker spec in the store
	local sid=$1 host=$2 del=$3 envs
	shift 3
	envs=$(printf '%s\n' "$@" | jq -R . | jq -sc .)
	rm -f "$tmp/store/$sid"
	jq -nc --arg sid "$sid" --arg h "$host" --argjson envs "$envs" --arg del "$del" '
		{spec: {service_type: "container", service_id: $sid, placement: {hosts: [$h]}, spec: {image: "x", envs: $envs}}, created: "x"}
		+ (if $del == "1" then {deleted: "x"} else {} end)' >"$tmp/store/$sid"
}
removed() { has "^ceph orch rm container.$1\$"; }

# --- U1: native ---------------------------------------------------------------------------------------------------
reset
run "U1 supported: on is native" ok 0 on ident /dev/sdy
check "U1 lsmcli on called" has 'lsmcli local-disk-ident-led-on --path /dev/sdy$'
check "U1 no ceph calls" no_ceph
run "U1 supported: off is native" ok 0 off ident /dev/sdy
check "U1 lsmcli off called" has 'lsmcli local-disk-ident-led-off --path /dev/sdy$'
check "U1 no ceph calls on off" no_ceph
run "U1 fault is native" ok 0 on fault /dev/sdy
check "U1 fault lsmcli" has 'lsmcli local-disk-fault-led-on --path /dev/sdy$'

# --- U2: fallback ---------------------------------------------------------------------------------------------------
reset
run "U2 not supported: on starts the blinker" nosupport 0 on ident /dev/sdy
check "U2 apply called" has '^ceph orch apply -i'
check "U2 one live spec" one_live
sid=$(live)
check "U2 service id" bash -c "[[ '$sid' =~ ^blink-ata-test-y-[0-9]+\$ ]]"
check "U2 BLINK_ID is the by-id link" live_env_is BLINK_ID ata-TEST_Y
check "U2 BLINK_ARG is the target" live_env_is BLINK_ARG /dev/sdy
check "U2 default window is 30 minutes" until_in 30
check "U2 image, host, privileged, entrypoint, mount" jq -e '
	.spec.spec | .image == "img:1" and .privileged == true and .entrypoint == "/usr/libexec/ceph-nix/blink-disk"
	and .volume_mounts["/dev"] == "/dev" and .uid == 0 and .gid == 0' "$tmp/store/$sid"
check "U2 placed on this host" jq -e '.spec.placement.hosts == ["node1"] and .spec.service_type == "container"' "$tmp/store/$sid"
run "U2 no LED plugin falls back" missing-plugin 0 on ident /dev/sdy
check "U2 still one live spec" one_live

# --- U3: --minutes --------------------------------------------------------------------------------------------------
reset
run "U3 --minutes 5" nosupport 0 on ident /dev/sdy --minutes 5
check "U3 window is 5 minutes" until_in 5
for bad in 0 1441 abc; do
	run "U3 --minutes $bad is a usage error" nosupport 2 on ident /dev/sdy --minutes "$bad"
done
run "U3 --minutes without a value" nosupport 2 on ident /dev/sdy --minutes
run "U3 off accepts --minutes" nosupport 0 off ident /dev/sdy --minutes 5

# --- U4: one disk, many names ---------------------------------------------------------------------------------------
for t in sdy /dev/sdy /t/links/pci-0000:00:1f.2-ata-1 /t/byid/ata-TEST_Y /t/byid/wwn-0x5000y; do
	reset
	run "U4 on $t" nosupport 0 on ident "$t"
	check "U4 $t: BLINK_ID" live_env_is BLINK_ID ata-TEST_Y
done

# --- U5: on twice replaces ------------------------------------------------------------------------------------------
reset
run "U5 on" nosupport 0 on ident /dev/sdy
first=$(live)
run "U5 on again" nosupport 0 on ident /dev/sdy
check "U5 the first blinker is removed" removed "$first"
check "U5 one live spec" one_live
check "U5 under another name" bash -c "[ '$(live)' != '$first' ]"

# --- U6: on by kernel name, off by by-id link -------------------------------------------------------------------------
reset
run "U6 on by kernel name" nosupport 0 on ident sdy
sid=$(live)
run "U6 off by another name of the disk" nosupport 0 off ident /t/byid/wwn-0x5000y
check "U6 removed" removed "$sid"
check "U6 nothing live" none_live

# --- U7: off for a disk that is gone ------------------------------------------------------------------------------------
reset
seed blink-gone-1 node1 0 BLINK_ID=ata-GONE_G BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdg
seed blink-other-1 node1 0 BLINK_ID=ata-TEST_Y BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdy
run "U7 off for a node that is gone" nosupport 0 off ident /dev/sdg
check "U7 removed through BLINK_ARG" removed blink-gone-1
check "U7 the other blinker stays" bash -c "! grep -q 'orch rm container.blink-other-1' $tmp/calls"
check "U7 lsmcli not called" no_lsmcli
run "U7 off for a node that is gone, nothing to remove" nosupport 0 off ident /dev/sdg
check "U7 no rm" bash -c "! grep -q 'orch rm' $tmp/calls"
run "U7 off fault for a node that is gone" nosupport 1 off fault /dev/sdg

# --- U8: refusals and stacked devices -------------------------------------------------------------------------------------
reset
run "U8 no by-id link" nosupport 1 on ident /dev/sdw
check "U8 no by-id link: nothing applied" no_orch
run "U8 over two disks" nosupport 1 on ident /dev/dm-7
check "U8 two disks: said so" grep -q 'several disks' "$tmp/out"
check "U8 two disks: nothing applied" no_orch
run "U8 NVMe has no fallback" nosupport 1 on ident /dev/nvme9n1
check "U8 NVMe: nothing applied" no_orch
run "U8 target that does not exist" nosupport 1 on ident /dev/sdg
run "U8 partition is its disk" ok 0 on ident /dev/sdy1
check "U8 partition: lsmcli gets the disk" has 'lsmcli local-disk-ident-led-on --path /dev/sdy$'
run "U8 LV over a partition is the disk" ok 0 on ident /dev/dm-8
check "U8 LV: lsmcli gets the disk" has 'lsmcli local-disk-ident-led-on --path /dev/sdy$'
run "U8 LV in the fallback" nosupport 0 on ident /dev/dm-8
check "U8 LV: BLINK_ID of the disk" live_env_is BLINK_ID ata-TEST_Y
check "U8 LV: BLINK_ARG as given" live_env_is BLINK_ARG /dev/dm-8

# --- U9: multipath ------------------------------------------------------------------------------------------------------
for t in /dev/sdp /dev/sdq /dev/dm-9 /t/links/mapper-mpatha; do
	reset
	run "U9 multipath on $t" nosupport 0 on ident "$t"
	check "U9 $t: BLINK_ID of the map" live_env_is BLINK_ID wwn-0x600mp
	check "U9 $t: lsmcli tried the first leg" has 'lsmcli local-disk-ident-led-on --path /dev/sdp$'
	check "U9 $t: and the second" has 'lsmcli local-disk-ident-led-on --path /dev/sdq$'
	check "U9 $t: first leg first" bash -c "[ \$(grep -n 'path /dev/sdp\$' $tmp/calls | cut -d: -f1) -lt \$(grep -n 'path /dev/sdq\$' $tmp/calls | cut -d: -f1) ]"
done
run "U9 one leg is enough" ok 0 on ident /dev/dm-9
check "U9 first leg only" bash -c "grep -q 'path /dev/sdp\$' $tmp/calls && ! grep -q 'path /dev/sdq' $tmp/calls"
check "U9 no ceph calls" no_ceph
reset
run "U9 on" nosupport 0 on ident /dev/sdp
run "U9 off by the other leg" nosupport 0 off ident /dev/sdq
check "U9 removed" none_live

# --- U10: no usable ceph CLI ---------------------------------------------------------------------------------------------
reset
seed blink-keep-1 node1 0 BLINK_ID=ata-TEST_Y BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdy
for mode in down hang; do
	for c in on off; do
		FAKE_CEPH=$mode run "U10 $c with ceph $mode" nosupport 1 $c ident /dev/sdy
		check "U10 $c/$mode: no orch call" no_orch
		check "U10 $c/$mode: names off --all" grep -q 'off --all' "$tmp/out"
		check "U10 $c/$mode: nothing changed" one_live
	done
done
FAKE_CEPH=down run "U10 off --all with ceph down" nosupport 1 off --all
check "U10 off --all: no orch call" no_orch

# --- U11: off --all -------------------------------------------------------------------------------------------------------
reset
seed blink-a-1 node1 0 BLINK_ID=a BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdy
seed blink-b-1 node1 0 BLINK_ID=b BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdz
seed blink-c-1 node2 0 BLINK_ID=c BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdy
seed blink-d-1 node1 1 BLINK_ID=d BLINK_UNTIL=9999999999 BLINK_ARG=/dev/sdp
run "U11 off --all" nosupport 0 off --all
check "U11 node1's two removed" bash -c "grep -q 'orch rm container.blink-a-1' $tmp/calls && grep -q 'orch rm container.blink-b-1' $tmp/calls"
check "U11 node2's and the deleted one stay" bash -c "! grep -q 'container.blink-c-1' $tmp/calls && ! grep -q 'container.blink-d-1' $tmp/calls"
run "U11 off --all node2" nosupport 0 off --all node2
check "U11 node2's removed" removed blink-c-1
check "U11 nothing live" none_live
run "U11 off --all again" nosupport 0 off --all
check "U11 nothing to remove" bash -c "! grep -q 'orch rm' $tmp/calls"

# --- U12: the first version's blinker --------------------------------------------------------------------------------------
reset
seed blink-dev-sdz node1 0 BLINK_DEV=/dev/sdz
run "U12 off removes a legacy blinker" nosupport 0 off ident /dev/sdz
check "U12 removed" removed blink-dev-sdz
seed blink-dev-sdz node1 0 BLINK_DEV=/dev/sdz
run "U12 off --all removes it too" nosupport 0 off --all
check "U12 removed by --all" removed blink-dev-sdz
seed blink-dev-sdz node1 0 BLINK_DEV=/dev/sdz
run "U12 on replaces it" nosupport 0 on ident /dev/sdz
check "U12 replaced" removed blink-dev-sdz
check "U12 one live spec" one_live

# --- U13: queued orch, no fallback, real errors, usage -----------------------------------------------------------------------
reset
FAKE_ORCH=queued run "U13 queued: on" nosupport 0 on ident /dev/sdy
check "U13 queued: said so" grep -q 'queued' "$tmp/out"
check "U13 queued: applied anyway" one_live
FAKE_ORCH=queued run "U13 queued: off" nosupport 0 off ident /dev/sdy
check "U13 queued: removed" none_live
run "U13 fault: not supported has no fallback" nosupport 1 on fault /dev/sdy
check "U13 fault: no ceph calls" no_ceph
run "U13 other error: on fails" denied 13 on ident /dev/sdy
check "U13 other error: no fallback" no_ceph
run "U13 other error (bad path): on fails" badpath 4 on ident /dev/sdy
check "U13 bad path: no fallback" no_ceph
run "U13 other error: off fails" denied 13 off ident /dev/sdy
check "U13 other error off: no fallback" no_ceph
run "U13 usage: unknown light" ok 2 on bogus /dev/sdy
run "U13 usage: no target" ok 2 on ident
run "U13 usage: unknown command" ok 2 blink
run "U13 usage: unknown option" ok 2 on ident /dev/sdy --hours 2

# --- U14: install -----------------------------------------------------------------------------------------------------------
tpl="/usr/libexec/ceph-nix/device-light {{ 'on' if on else 'off' }} {{ ident_fault }} '{{ path or dev }}'"
run "U14 install" ok 0 install
check "U14 today's template, byte for byte" grep -qxF "ceph config-key set mgr/cephadm/blink_device_light_cmd $tpl" "$tmp/calls"
run "U14 install --minutes 60" ok 0 install --minutes 60
check "U14 template with the option" grep -qxF "ceph config-key set mgr/cephadm/blink_device_light_cmd $tpl --minutes 60" "$tmp/calls"
run "U14 install --minutes 0" ok 2 install --minutes 0

[ "$fails" = 0 ] || { echo "$fails failures"; exit 1; }
echo "device-light decision logic OK"

# --- blink-disk --------------------------------------------------------------------------------------------------------------
# podman run -d with the loop devices as /dev/blk0 and /dev/blk1; the reads are counted by the kernel for the loop device
bfails=0
bdisk0=$(sudo losetup -f --show "$tmp/disk.sdw")
loops+=("$bdisk0")
bdisk1=$(sudo losetup -f --show "$tmp/disk.sdz")
loops+=("$bdisk1")
reads() { awk '{print $1}' "/sys/block/${1##*/}/stat"; }
blink_start() { # blink_start UNTIL_EPOCH
	$engine rm -f blk-b >/dev/null 2>&1 || true
	$engine run -d --name blk-b -v "$tmp:/t" --device "$bdisk0:/dev/blk0" --device "$bdisk1:/dev/blk1" \
		-e BLINK_ID=blinktest -e "BLINK_UNTIL=$1" -e BYID_DIR=/t/bbyid \
		--entrypoint /usr/libexec/ceph-nix/blink-disk "$image" >/dev/null
}
blink_running() { [ "$($engine inspect -f '{{.State.Running}}' blk-b)" = true ]; }
blink_lines() { $engine logs blk-b 2>&1 | grep -c "blink-disk: .*$1" || true; }
bcheck() { # bcheck DESCRIPTION CONDITION...
	local d=$1
	shift
	if "$@"; then echo "ok   $d"; else
		echo "FAIL $d"
		$engine logs blk-b 2>&1 | tail -n 20
		bfails=$((bfails + 1))
	fi
}
rising() { # rising DEVICE: the reads of the device grow within 8 s
	local a b
	a=$(reads "$1")
	for _ in 1 2 3 4 5 6 7 8; do
		sleep 1
		b=$(reads "$1")
		[ $((b - a)) -gt 1000 ] && return 0
	done
	return 1
}
quiet_device() { # quiet_device DEVICE: no burst in 3 s (stray reads are a handful)
	local a b
	a=$(reads "$1")
	sleep 3
	b=$(reads "$1")
	[ $((b - a)) -lt 100 ]
}

# B1: reads rise on the linked device
ln -sfn /dev/blk0 "$tmp/bbyid/blinktest"
blink_start $(($(date +%s) + 300))
bcheck "B1 reads rise on the linked device" rising "$bdisk0"
bcheck "B1 no reads on the other device" quiet_device "$bdisk1"

# B4: the link is re-pointed: the reads follow
ln -sfn /dev/blk1 "$tmp/bbyid/blinktest"
bcheck "B4 reads move to the new device" rising "$bdisk1"
bcheck "B4 and stop on the old one" quiet_device "$bdisk0"

# B5: the link vanishes: one error line, still running, quiet
rm -f "$tmp/bbyid/blinktest"
sleep 3
bcheck "B5 still running" blink_running
bcheck "B5 one read error line" [ "$(blink_lines 'read error')" = 1 ]
sleep 5
bcheck "B5 line count stable" [ "$(blink_lines 'read error')" = 1 ]
bcheck "B5 no reads" quiet_device "$bdisk1"

# B2: the deadline
ln -sfn /dev/blk0 "$tmp/bbyid/blinktest"
blink_start $(($(date +%s) + 6))
sleep 14
bcheck "B2 still running after the deadline" blink_running
bcheck "B2 reads stopped" quiet_device "$bdisk0"
bcheck "B2 exactly one time-limit line" [ "$(blink_lines 'time limit')" = 1 ]

# B3: no link: idle, stops at once with exit 0
rm -f "$tmp/bbyid/blinktest"
blink_start $(($(date +%s) + 300))
sleep 3
bcheck "B3 running" blink_running
bcheck "B3 one not-present line" [ "$(blink_lines 'not present')" = 1 ]
bcheck "B3 no reads" quiet_device "$bdisk0"
t0=$(date +%s)
$engine stop blk-b >/dev/null
bcheck "B3 stop returns at once" [ $(($(date +%s) - t0)) -lt 5 ]
bcheck "B3 exit code 0" [ "$($engine inspect -f '{{.State.ExitCode}}' blk-b)" = 0 ]
$engine rm -f blk-b >/dev/null

[ "$bfails" = 0 ] || { echo "$bfails blink-disk failures"; exit 1; }
echo "blink-disk OK"
