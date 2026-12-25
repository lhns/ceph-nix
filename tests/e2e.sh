#!/usr/bin/env bash
# ceph-csi's acceptance e2e (the specs labelled "acceptance" in upstream's .github/workflows/e2e-minikube-acceptance.yaml)
# against a Rook cluster running our Ceph image. Adapted from lhns/ceph-csi-x86-64-v2's test/e2e.sh.
#   e2e.sh CEPH_IMAGE [K8S_MINOR]
# CEPH_IMAGE is a docker image on this machine (the loaded image). ceph-csi is upstream at the tag pinned in
# tests/ceph-csi.json, with that repo's image (pinned by digest there) deployed under the name upstream's scripts use.
# Bump both together by hand when lhns/ceph-csi-x86-64-v2 releases.
# Needs: docker, go, jq and sudo; runs minikube.
set -xeEuo pipefail
ceph_image=$1 minor=${2:-1.35}
here=$(cd "$(dirname "$0")" && pwd)
work=${E2E_DIR:-$PWD/e2e-work}
logdir=/tmp/acceptance-e2e-logs

pins=$here/ceph-csi.json
tag=${CEPH_CSI_TAG:-$(jq -r .tag "$pins")}
ours=$(jq -r .image "$pins")
[ "$tag" = "$(jq -r .tag "$pins")" ] || ours=ghcr.io/lhns/ceph-csi-x86-64-v2:$tag # an overridden tag is unpinned
echo "ceph-csi $tag"
mkdir -p "$work"
mirror_port=18765 # clear of the ports Kubernetes uses on the host
if [ ! -d "$work/ceph-csi" ]; then
	git clone --depth 1 --branch "$tag" https://github.com/ceph/ceph-csi "$work/ceph-csi"
	# Upstream's setClusterName does not wait for the plugin rollout it causes, so the first RBD PVC can reach a
	# ctrlplugin that is being replaced, which leaks the volume's journal object (the omap count check fails).
	git -C "$work/ceph-csi" apply "$here/ceph-csi-e2e-setclustername.patch"
	sed -i "s#https://raw.githubusercontent.com/#http://127.0.0.1:$mirror_port/#g" \
		"$work"/ceph-csi/scripts/{install-snapshot,deploy-ceph-csi-operator,rook}.sh
fi
cd "$work/ceph-csi"

set -a
# shellcheck disable=SC1091
source build.env
set +a

# Upstream's scripts fetch manifests from raw.githubusercontent.com, some with `curl -o` without --fail. Twice it
# answered with a 470-byte error page, which curl saved and kubectl then failed to parse. So serve the manifests
# from clones of the pinned refs on a local server; the sed above points the scripts at it. A failed clone fails the run.
mirror=$work/raw-mirror
mirror_clone() { # OWNER/REPO REF DIR...: sparse clone laid out like raw.githubusercontent.com/OWNER/REPO/REF/
	local dir=$mirror/$1/$2
	if [ ! -d "$dir" ]; then
		git clone --depth 1 --branch "$2" --filter=blob:none --sparse "https://github.com/$1" "$dir"
		git -C "$dir" sparse-checkout set "${@:3}"
	fi
}
mirror_clone kubernetes-csi/external-snapshotter "$SNAPSHOT_VERSION" deploy/kubernetes/snapshot-controller client/config/crd
mirror_clone ceph/ceph-csi-operator "${CEPH_CSI_OPERATOR_VERSION/#latest/main}" deploy # upstream maps latest to main/all-in-one
mirror_clone rook/rook "$ROOK_VERSION" deploy/examples
python3 -m http.server "$mirror_port" --bind 127.0.0.1 --directory "$mirror" >"$work/raw-mirror.log" 2>&1 &
mirror_pid=$!
trap 'kill $mirror_pid || true' EXIT
for _ in $(seq 20); do
	curl -sf "http://127.0.0.1:$mirror_port/rook/rook/$ROOK_VERSION/deploy/examples/common.yaml" -o /dev/null && break
	sleep 0.5
done
curl -sf "http://127.0.0.1:$mirror_port/rook/rook/$ROOK_VERSION/deploy/examples/common.yaml" -o /dev/null

KUBE_VERSION=$(curl -sfL "https://dl.k8s.io/release/stable-$minor.txt")
export KUBE_VERSION CONTAINER_CMD=docker

# What upstream's scripts deploy is quay.io/cephcsi/cephcsi:<CSI_IMAGE_VERSION>; use the rebuilt image under that name.
docker pull "$ours"
docker tag "$ours" "quay.io/cephcsi/cephcsi:$CSI_IMAGE_VERSION"
# Rook runs this one. VM_DRIVER=none (build.env): the host's docker is the node, so tagging is all it takes.
# Not a registry name, so nothing pulls it.
export ROOK_CEPH_CLUSTER_IMAGE=localhost/ceph-nix:e2e
docker tag "$ceph_image" "$ROOK_CEPH_CLUSTER_IMAGE"

collect() { # upstream's collect_logs, plus the namespaces it doesn't cover
	local n p
	cd "$work/ceph-csi"
	scripts/github-action-helper.sh collect_logs || true
	mkdir -p "$logdir"
	kubectl describe pvc -A >"$logdir/pvc-describe.txt" 2>&1 || true
	for n in $(kubectl get ns -o name | grep -E 'cephcsi|ceph-csi|rook|k8s-storage' | cut -d/ -f2); do
		kubectl -n "$n" get all,events -o wide >"$logdir/$n-all.txt" 2>&1 || true
		for p in $(kubectl -n "$n" get pods -o name); do
			kubectl -n "$n" logs "$p" --all-containers --prefix >"$logdir/$n-${p#pod/}.log" 2>&1 || true
			kubectl -n "$n" logs "$p" --all-containers --prefix --previous >"$logdir/$n-${p#pod/}.previous.log" 2>&1 || true
		done
	done
}
trap collect ERR

# `make e2e.test` first checks for the Ceph headers, which the e2e module itself doesn't use
(cd e2e && go test -mod=vendor -c -o ../e2e.test ./)
for i in 1 2 3; do
	scripts/github-action-helper.sh install_minikube_prereqs
	! ls /usr/local/bin/cri-dockerd /usr/local/bin/crictl /opt/cni/bin/bridge /etc/systemd/system/cri-docker.service \
		/etc/systemd/system/cri-docker.socket >/dev/null || break
	sleep 30
done
sudo sysctl fs.protected_regular=0
MEMORY=6144 scripts/minikube.sh up
# The OSD's disk. Upstream's find_extra_block_dev takes the first disk that is neither boot nor root, and creates a
# 20 GiB iSCSI disk only when there is none. Some runners (hostnames ip-10-*) have a 3 GiB zram swap and a second NVMe
# that backs the copy-on-write root: it takes zram0, which Rook skips as under 5 GB, the cluster gets no OSD and
# deploy-rook times out. Its next pick would be the root's disk. So every runner gets the iSCSI disk, as upstream
# builds it, named by its by-path link (prepare_disk takes BLOCK).
iscsi_disk() { # sets BLOCK
	local tgt=iqn.2026-07.target.local:disk1 ini=iqn.2026-07.initiator.local
	sudo apt-get install -y -q targetcli-fb open-iscsi
	truncate -s 20G "$work/iscsi-disk.img"
	sudo targetcli /backstores/fileio create disk1 "$work/iscsi-disk.img" 20G
	sudo targetcli /iscsi create "$tgt"
	sudo targetcli "/iscsi/$tgt/tpg1/luns" create /backstores/fileio/disk1
	echo "InitiatorName=$ini" | sudo tee /etc/iscsi/initiatorname.iscsi >/dev/null
	sudo targetcli "/iscsi/$tgt/tpg1/acls" create "$ini"
	sudo iscsiadm -m discovery -t sendtargets -p 127.0.0.1
	sudo iscsiadm -m node --login
	local link=/dev/disk/by-path/ip-127.0.0.1:3260-iscsi-$tgt-lun-0
	for _ in $(seq 30); do [ -b "$link" ] && break; sleep 1; done
	BLOCK=$(basename "$(readlink -f "$link")")
	[ -b "/dev/$BLOCK" ]
}
iscsi_disk
export BLOCK
scripts/github-action-helper.sh prepare_disk
scripts/minikube.sh cephcsi
scripts/minikube.sh k8s-sidecar

scripts/deploy-ceph-csi-operator.sh deploy
scripts/minikube.sh install-snapshotter
ROOK_DEPLOY_TIMEOUT=600 KUBECTL_RETRY_DELAY=5 scripts/minikube.sh deploy-rook
kubectl -n rook-ceph get cephcluster -o wide
# the cluster must really run our image
kubectl -n rook-ceph get pods -l app=rook-ceph-mon -o jsonpath='{.items[*].spec.containers[*].image}' | grep -q ceph-nix

# The first spec runs `ceph fsid` in the toolbox (ceph-csi's getClusterID) and gives up after ~12 s. deploy-rook
# neither waits for the toolbox nor can its readiness say anything: the container reports Ready before it has
# written /etc/ceph/ceph.conf, and until then exec fails ("container not found", then "unable to get monitor info").
# Wait for the exact command to work.
toolbox_ready=0
for _ in $(seq 60); do
	if kubectl -n rook-ceph exec deploy/rook-ceph-tools -- ceph --connect-timeout 5 fsid; then toolbox_ready=1; break; fi
	sleep 5
done
if [ "$toolbox_ready" != 1 ]; then
	echo "the rook-ceph-tools toolbox can't run 'ceph fsid' after 300 s"
	kubectl -n rook-ceph get pods -o wide || true
	kubectl -n rook-ceph describe deploy/rook-ceph-tools || true
	kubectl -n rook-ceph logs deploy/rook-ceph-tools --all-containers --tail=100 || true
	kubectl -n rook-ceph exec deploy/rook-ceph-tools -- sh -c 'ls -l /etc/ceph; cat /etc/ceph/ceph.conf' || true
	exit 1
fi

cd e2e
log=$work/e2e-output.log
../e2e.test -test.v -ginkgo.v --ginkgo.label-filter=acceptance --ginkgo.timeout=40m --deploy-timeout=10 \
	--test-rbd=true --test-cephfs=true --test-nfs=true --test-nvmeof=false \
	--deploy-rbd=false --deploy-cephfs=false --operator-deployment --skip-vault=true 2>&1 | tee "$log"
# a suite that skips every spec passes; fail it instead
grep -o 'Ran [0-9]* of [0-9]* Specs' "$log" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
if grep -q 'Ran 0 of' "$log"; then echo "no spec ran"; exit 1; fi
