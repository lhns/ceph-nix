# VM test for the contract that a disk-move tool relies on: `ceph cephadm osd activate <host>` adopts the OSDs whose LVs
# are on that host (patch 0065), and cephadm cleans up the old host's records by itself. Two nodes on the nixos-cloudinit
# base, as in ceph-host.nix; mon and mgr on node1 only, so that node2 can crash. The movable OSDs are created from named
# OSD specs (mvplain, mvenc encrypted, mvdb with a separate DB disk), so `osd activate` must not skip named-spec OSDs
# (ceph/ceph#69247, patch 0064). The disks are qcow2 images that QEMU hot-unplugs on one node and hot-plugs on the other.
# Asserted:
# - the three OSDs are stopped on node1, disks 1 to 3 move to node2 (no LVM command there), the DB disk stays behind;
# - `osd activate node2` deploys the plain and the encrypted OSD with the same osd fsids (dm-crypt open on node2), and
#   REFUSES the OSD whose DB LV is missing: the output says "osd.N not deployed: db LV <uuid> not found", health warning
#   CEPHADM_OSD_INCOMPLETE lists it, and node2 has no record or data dir of it;
# - CRUSH follows at boot (host node2) with weight and device class unchanged (there is no hold);
# - without any command, cephadm's serve loop removes node1's stopped records of the adopted OSDs (rm-daemon --force,
#   data dir in /var/lib/ceph/<fsid>/removed/, the auth key stays) and keeps the record of the refused OSD;
# - when the DB disk arrives, a second `osd activate node2` deploys it, the warning clears and its old record goes too;
# - `ceph device ls` locates the moved disks on node2; object checksums and a clean deep scrub after the move;
# - node2 crashes and all four disks plug into node1: `osd activate node1` adopts the three OSDs while node2 is offline,
#   the offline node2's cached records are dropped, and when node2 returns its stale records are removed for real.
#
# Slow (about 45 minutes, 2 GB image), so it is a package run by .github/workflows/vm-tests.yml, not a check.
{
  pkgs,
  self,
  nixos-cloudinit,
  # Which of the flake's Ceph tracks to run: tentacle or umbrella.
  track ? "tentacle",
}:

let
  inherit (pkgs) lib;

  common = import ./common.nix { inherit pkgs; };

  packages = self.packages.x86_64-linux;
  cephPkg = packages."ceph-${track}";
  ours = packages."ceph-image-${track}";
  cephadm = packages."cephadm-${track}";

  # load the image into the VM's podman, and the name:tag it carries
  loadImage =
    if track == "tentacle" then
      "set -o pipefail; ${ours} | podman load"
    else
      "podman load -i ${common.imageTar ours}";
  imageSource = "localhost/ceph-nix:${cephPkg.version}";
  timeoutHours = if track == "tentacle" then 3 else 5;

  registry = "node1:5000";
  image = "${registry}/ceph/ceph:test";

  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;

  # The nixos-cloudinit base, minus what a VM test cannot provide.
  base =
    hostName:
    { lib, ... }:
    {
      imports = [ nixos-cloudinit.nixosModules.default ];
      # No datasource in the test; cloud-init would set the hostname.
      services.cloud-init.enable = lib.mkForce false;
      networking.hostName = lib.mkForce hostName;
      # The test VM has no partition table to grow.
      boot.growPartition = lib.mkForce false;
      system.stateVersion = "26.05";
    };

  disk = serial: size: {
    inherit size;
    driveConfig.deviceExtraOpts.serial = serial;
  };

  host = {
    imports = [ self.nixosModules.ceph-host ];
    services.ceph-host = {
      enable = true;
      inherit image;
      cephadmPackage = cephadm.host;
      client.package = packages."ceph-client-${track}";
      orchestratorKeys = [ keys.snakeOilPublicKey ];
      # cephadm opens its daemons' ports to the test network through the firewall-cmd shim (ADR 0021)
      firewall.clusterSource = "192.168.1.0/24";
    };
    networking.nftables.enable = true;
    # What a site declares open to all: the mon and the 6800-7300 range (the shim's services ceph-mon and ceph)
    networking.firewall.allowedTCPPorts = [
      3300
      6789
    ];
    networking.firewall.allowedTCPPortRanges = [
      {
        from = 6800;
        to = 7300;
      }
    ];
    virtualisation.containers.registries.insecure = [ registry ];
    # the encrypted OSD must open on both hosts (ceph-volume's cryptsetup runs in a container, which cannot load it)
    boot.kernelModules = [ "dm_crypt" ];
    # Test VMs ship without switch-to-configuration.
    system.switch.enable = true;
    virtualisation = {
      cores = 2;
      memorySize = 5120;
      diskSize = 24576; # the image is loaded, pushed to the registry and pulled
      qemu.options = lib.mkAfter [
        "-cpu ${common.maskedCpu}"
        # cold virtio-scsi controller: the movable disks are hot-added to it (the stay-put disks are virtio-blk)
        "-device virtio-scsi-pci,id=scsi0"
      ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "osd-move";
  globalTimeout = timeoutHours * 3600;
  meta.timeout = timeoutHours * 3600;
  skipTypeCheck = true;

  nodes = {
    node1 = {
      imports = [
        (base "node1")
        host
      ];
      virtualisation.emptyDiskImages = [ (disk "N1STAY" 8192) ];
      services.dockerRegistry = {
        enable = true;
        listenAddress = "0.0.0.0";
        port = 5000;
        openFirewall = true;
      };
      # No internet: node1 serves time to node2, or the mons see skew from the 1 s RTC.
      services.chrony.extraConfig = ''
        local stratum 10
        allow 192.168.1.0/24
      '';
      networking.firewall.allowedUDPPorts = [ 123 ];
    };
    node2 = {
      imports = [
        (base "node2")
        host
      ];
      virtualisation.emptyDiskImages = [ (disk "N2STAY" 8192) ];
      services.chrony.servers = [ "node1" ];
      services.chrony.extraConfig = "makestep 0.1 -1";
    };
  };

  testScript =
    { nodes, ... }:
    ''
      import json
      import subprocess
      import time

      ip1 = "${nodes.node1.networking.primaryIPAddress}"
      ip2 = "${nodes.node2.networking.primaryIPAddress}"
      hosts = [node1, node2]
      NOBJ = 64

      # The movable disks: qcow2 images next to the VM state, hot-plugged on whichever node holds them.
      IMG = {n: node1.state_dir.parent / f"move{n}.qcow2" for n in (1, 2, 3, 4)}
      DISK = {n: f"/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_MOVE{n}" for n in (1, 2, 3, 4)}
      for img in IMG.values():
          subprocess.run(["${pkgs.qemu_kvm}/bin/qemu-img", "create", "-f", "qcow2", str(img), "8G"], check=True)


      def run(m, cmd, timeout=900):
          # stdin: `cephadm shell` runs podman -i, which otherwise waits on the test backdoor's stdin
          rc, out = m.execute(f"( {cmd} ) </dev/null 2>&1", timeout=timeout)
          print(f"[{m.name}] $ {cmd}\n[rc={rc}]\n{out}")
          return rc, out


      def ok(m, cmd, timeout=900):
          rc, out = run(m, cmd, timeout)
          assert rc == 0, f"{m.name}: '{cmd}' failed"
          return out


      def ceph(cmd, timeout=600):
          return ok(node1, f"cephadm shell -- ceph {cmd}", timeout)


      def quiet(cmd, timeout=600):
          # stdout only: cephadm shell chatters on stderr
          return node1.succeed(f"cephadm shell -- {cmd} </dev/null 2>/dev/null", timeout=timeout).strip()


      def silent_rc(m, cmd, timeout=600):
          # exit status only, nothing printed: for commands that would show a key
          rc, _ = m.execute(f"( {cmd} ) </dev/null >/dev/null 2>&1", timeout=timeout)
          return rc


      def ceph_status():
          rc, out = node1.execute("cephadm shell -- ceph -s -f json </dev/null 2>/dev/null", timeout=600)
          return json.loads(out.strip().splitlines()[-1]) if rc == 0 else None


      def diagnostics():
          for c in ["health detail", "orch ps", "orch host ls", "osd tree", "log last 100 cephadm"]:
              run(node1, f"cephadm shell -- ceph {c}", 600)
          for m in hosts:
              try:
                  run(m, "systemctl list-units 'ceph*' --all --no-pager")
                  run(m, "journalctl -u 'ceph*' --no-pager -n 150")
              except Exception as e:  # a crashed node
                  print(f"no diagnostics from {m.name}: {e}")


      def jsonq(cmd):
          out = quiet(cmd)
          try:
              return json.loads(out)
          except ValueError:
              return json.loads(out.splitlines()[-1])


      def wait_until(what, fn, timeout=300, interval=10):
          deadline = time.time() + timeout
          while True:
              try:
                  if fn():
                      return
              except Exception as e:
                  print(f"{what}: {e}")
              if time.time() > deadline:
                  raise Exception(f"timeout waiting for {what}")
              time.sleep(interval)


      def wait_healthy(osds, timeout=2400):
          start = time.time()
          last = None
          while time.time() - start < timeout:
              s = ceph_status()
              if s:
                  health = s["health"]["status"]
                  om = s["osdmap"]
                  summary = (health, om["num_osds"], om["num_up_osds"], om["num_in_osds"],
                             sorted(s["health"].get("checks", {}).keys()), s["pgmap"].get("pgs_by_state", []))
                  if summary != last:
                      print(f"[{int(time.time() - start)}s] {summary}")
                      last = summary
                  if om["num_up_osds"] == osds and om["num_in_osds"] == osds and health == "HEALTH_OK":
                      return
              time.sleep(20)
          diagnostics()
          raise Exception(f"cluster not HEALTH_OK with {osds} OSDs after {timeout}s")


      # Up, in and active+clean, without the health checks (see ceph-host.nix: stale slow-op reports outlive a wait).
      def osds_up_clean(osds):
          s = ceph_status()
          if not s:
              return False
          om, pgs = s["osdmap"], s["pgmap"]
          states = {p["state_name"]: p["count"] for p in pgs.get("pgs_by_state", [])}
          print(f"osdmap {om['num_up_osds']}/{om['num_in_osds']}/{om['num_osds']}, pgs {states}")
          return (om["num_up_osds"] == osds and om["num_in_osds"] == osds and pgs.get("num_pgs", 0) > 0
                  and states == {"active+clean": pgs["num_pgs"]})


      def dev(m, serial):
          return m.succeed(f"readlink -f /dev/disk/by-id/virtio-{serial}").strip()


      # QEMU monitor and the hot-plug of a movable disk (the image lock needs device_del, the
      # DEVICE_DELETED event and drive_del on the old node before the new node opens the file).
      def hmp(m, cmd):
          out = m.send_monitor_command(cmd)
          print(f"[{m.name}] (qemu) {cmd}\n{out}")
          return out


      def plug(m, n):
          hmp(m, f"drive_add 0 if=none,id=mv{n},file={IMG[n]},format=qcow2")
          hmp(m, f"device_add scsi-hd,bus=scsi0.0,drive=mv{n},id=mv{n}dev,serial=MOVE{n}")
          m.wait_until_succeeds(f"test -b {DISK[n]}", timeout=60)


      def unplug(m, n):
          hmp(m, f"device_del mv{n}dev")
          evt = m.wait_for_qmp_event(
              lambda e: e["event"] == "DEVICE_DELETED" and e["data"].get("device") == f"mv{n}dev", timeout=120)
          print(f"[{m.name}] {evt}")
          hmp(m, f"drive_del mv{n}")  # the drive may already be gone with the device: only printed
          m.wait_until_fails(f"test -b {DISK[n]}", timeout=60)


      # The tags of the OSD LVs on a host, only the keys we need: the lockbox secret is a tag too and is never printed.
      LV_KEYS = ("osd_id", "osd_fsid", "osdspec_affinity", "encrypted", "type", "db_uuid")


      def lvs_osd(m):
          out = m.succeed("lvs -o vg_name,lv_tags --noheadings --separator '|' 2>/dev/null")
          res = []
          for line in out.splitlines():
              if "|" not in line:
                  continue
              vg, tags = line.strip().split("|", 1)
              t = dict(x.split("=", 1) for x in tags.split(",") if "=" in x)
              if "ceph.osd_id" not in t:
                  continue
              res.append({"vg": vg, **{k: t.get(f"ceph.{k}", "") for k in LV_KEYS}})
          return res


      def lv_of(m, osd):
          found = [e for e in lvs_osd(m) if e["osd_id"] == str(osd) and e["type"] == "block"]
          assert len(found) == 1, (m.name, osd, found)
          return found[0]


      def osd_dump(n):
          return next(o for o in jsonq("ceph osd dump -f json")["osds"] if o["osd"] == n)


      def osd_up(n):
          return osd_dump(n)["up"] == 1


      def crush_state(n):
          tree = jsonq("ceph osd tree -f json")
          node = next(x for x in tree["nodes"] if x["type"] == "osd" and x["id"] == n)
          loc = jsonq(f"ceph osd find {n} -f json")["crush_location"]
          return {"host": loc.get("host"), "weight": node["crush_weight"], "class": node["device_class"]}


      def ps_host(host, refresh=True):
          # osd id -> orch ps record; an offline host is read from the mgr cache (no refresh)
          flag = " --refresh" if refresh else ""
          ps = jsonq(f"ceph orch ps {host}{flag} -f json")
          return {int(d["daemon_id"]): d for d in ps if d["daemon_type"] == "osd"}


      def ps_osd(host, n, refresh=True):
          return ps_host(host, refresh).get(n)


      def desc(rec):
          return rec and (rec.get("status_desc"), rec.get("status"))


      def osd_host(n):
          return jsonq(f"ceph osd metadata {n} -f json")["hostname"]


      def host_offline(host):
          hs = next(h for h in jsonq("ceph orch host ls -f json") if h["hostname"] == host)
          return "offline" in str(hs.get("status", "")).lower()


      def removed_entries(m):
          return m.succeed(f"ls /var/lib/ceph/{fsid}/removed/ 2>/dev/null || true").split()


      def in_removed(m, n):
          return any(e.startswith(f"osd.{n}_") for e in removed_entries(m))


      def auth_exists(n):
          return silent_rc(node1, f"cephadm shell -- ceph auth get osd.{n}") == 0


      def is_crypt(m, disk):
          return "crypt" in m.succeed(f"lsblk -nro TYPE {DISK[disk]}").split()


      def pg_stats(cmd):
          d = jsonq(cmd)
          return d if isinstance(d, list) else d.get("pg_stats", [])


      def spec_yaml(sid, path, encrypted, db=None):
          lines = ["service_type: osd", f"service_id: {sid}", "placement:", "  hosts: [node1]", "spec:",
                   "  data_devices:", f"    paths: [{path}]"]
          if db:
              lines += ["  db_devices:", f"    paths: [{db}]"]
          if encrypted:
              lines.append("  encrypted: true")
          return "\n".join(lines)


      def md5s(names):
          out = quiet("bash -c 'for n in " + " ".join(names) + "; do rados -p mvpool get $n - | md5sum; done'")
          return [line.split()[0] for line in out.splitlines()]


      # Object names whose PG is active right now: with the failure domain osd, a PG whose two replicas are both on
      # stopped OSDs is inactive and a write to it would hang.
      def writable_names(first, count):
          states = {p["pgid"]: p["state"] for p in pg_stats("ceph pg ls-by-pool mvpool -f json")}
          names, i = [], first
          while len(names) < count:
              assert i < first + 300, names
              if "active" in states.get(jsonq(f"ceph osd map mvpool obj{i} -f json")["pgid"], ""):
                  names.append(f"obj{i}")
              i += 1
          return names


      for m in hosts:
          m.start()
      for m in hosts:
          m.wait_for_unit("multi-user.target")
          m.wait_for_unit("sshd.service")
      for m in hosts:
          # the guests are v2-only, so everything below runs without AVX2
          m.succeed("test $(grep -c avx2 /proc/cpuinfo) = 0")

      try:
          with subtest("orchestrator key reaches root's authorized_keys"):
              node1.succeed("install -d -m 700 /root/.ssh")
              node1.copy_from_host("${keys.snakeOilPrivateKey}", "/root/.ssh/id_ed25519")
              node1.succeed("chmod 600 /root/.ssh/id_ed25519")
              for target in ["node1", "node2"]:
                  ok(node1, f"ssh -o StrictHostKeyChecking=no -o BatchMode=yes root@{target} cephadm check-host")

          with subtest("registry with the image"):
              node1.wait_for_unit("docker-registry.service")
              node1.wait_for_open_port(5000)
              ok(node1, "${loadImage}", 3600)
              ok(node1, "podman tag ${imageSource} ${image}")
              ok(node1, "podman push --tls-verify=false ${image}", 3600)
              # Re-pull so the local RepoDigest is the registry's: cephadm pins that digest for other hosts.
              ok(node1, "podman rmi ${imageSource} ${image} && podman pull ${image}", 1800)

          with subtest("bootstrap"):
              # --single-host-defaults: failure domain osd, pool size 2
              ok(node1, f"cephadm --image $(cat /etc/ceph-nix/image) bootstrap --mon-ip {ip1} --single-host-defaults "
                 "--skip-monitoring-stack --skip-dashboard", 3600)
              ceph("-s")
              ceph("config set osd osd_memory_target 939524096")
              # The CI VMs have slow disks and links; these warnings come and go and say nothing about the host.
              for code in ["BLUESTORE_SLOW_OP_ALERT", "OSD_SLOW_PING_TIME_BACK", "OSD_SLOW_PING_TIME_FRONT"]:
                  ceph(f"health mute {code} --sticky")
              fsid = quiet("ceph fsid")
              # mon and mgr on node1 only, before node2 joins, so that node2 can crash without a quorum loss
              ceph("orch apply mon --placement=node1")
              ceph("orch apply mgr --placement=node1")
              # node1 alone must be able to report node2's OSDs down after a crash
              ceph("config set mon mon_osd_min_down_reporters 1")
              # the serve loop's cleanup must not wait 10 minutes for a daemon refresh
              ceph("config set mgr mgr/cephadm/daemon_cache_timeout 60")

          with subtest("host add and the stay-put OSDs (unnamed)"):
              cpub = node1.succeed("cat /etc/ceph/ceph.pub").strip()
              node2.succeed(f"mkdir -p /root/.ssh && echo '{cpub}' >> /root/.ssh/authorized_keys")
              ceph(f"orch host add node2 {ip2}")
              ceph(f"orch daemon add osd node1:{dev(node1, 'N1STAY')}")
              ceph(f"orch daemon add osd node2:{dev(node2, 'N2STAY')}")
              wait_healthy(2)
              on2 = [d["daemon_type"] for d in jsonq("ceph orch ps node2 --refresh -f json") if d["daemon_type"] in ("mon", "mgr")]
              print(f"RESULT mon/mgr on node2: {on2}")
              assert not on2, on2

          with subtest("the movable OSDs from named specs, on node1 only"):
              for n in (1, 2, 3, 4):
                  plug(node1, n)
              paths = {n: node1.succeed(f"readlink -f {DISK[n]}").strip() for n in (1, 2, 3, 4)}
              wait_until("the movable disks in the inventory",
                         lambda: all(p in ceph("orch device ls node1 --refresh") for p in paths.values()), 300, 15)
              # placement node1 only: a spec that also covered node2 could adopt the moved OSD and hide the bug
              specs = [("mvplain", spec_yaml("mvplain", paths[1], False)),
                       ("mvenc", spec_yaml("mvenc", paths[2], True)),
                       ("mvdb", spec_yaml("mvdb", paths[3], False, db=paths[4]))]
              for sid, y in specs:
                  node1.succeed(f"cat > /var/tmp/{sid}.yaml <<'EOF'\n{y}\nEOF")
                  ok(node1, f"cephadm shell -m /var/tmp:/hostvar -- ceph orch apply -i /hostvar/{sid}.yaml")
              wait_until("5 OSDs", lambda: len(jsonq("ceph osd ls -f json")) == 5, 900, 15)
              wait_healthy(5)
              # production keeps OSD services unmanaged
              for sid, _ in specs:
                  ceph(f"orch set-unmanaged osd.{sid}")
              lvs = lvs_osd(node1)
              print(f"RESULT LV tags on node1: {lvs}")
              by = lambda aff, typ: next(e for e in lvs if e["osdspec_affinity"] == aff and e["type"] == typ)
              plain_lv, enc_lv, db_lv = by("mvplain", "block"), by("mvenc", "block"), by("mvdb", "block")
              P, E, D = int(plain_lv["osd_id"]), int(enc_lv["osd_id"]), int(db_lv["osd_id"])
              assert plain_lv["encrypted"] != "1" and enc_lv["encrypted"] == "1", (plain_lv, enc_lv)
              assert is_crypt(node1, 2) and not is_crypt(node1, 1)
              assert db_lv["db_uuid"] and by("mvdb", "db")["osd_id"] == str(D), db_lv
              db_uuid = db_lv["db_uuid"]
              movable = {P: plain_lv, E: enc_lv, D: db_lv}
              fsids = {n: lv["osd_fsid"] for n, lv in movable.items()}
              print(f"RESULT movable OSDs: plain osd.{P}, encrypted osd.{E}, osd.{D} with a separate DB LV {db_uuid}; fsids {fsids}")

          with subtest("a CRUSH weight and device class that are not the defaults"):
              for n, w in [(P, "0.05"), (E, "0.06")]:
                  ceph(f"osd crush reweight osd.{n} {w}")
                  ceph(f"osd crush rm-device-class osd.{n}")
                  ceph(f"osd crush set-device-class mvclass osd.{n}")
              before = {n: crush_state(n) for n in (P, E)}
              print(f"RESULT CRUSH before: {before}")
              for n in (P, E):
                  assert before[n]["host"] == "node1" and before[n]["class"] == "mvclass", before[n]
                  assert abs(before[n]["weight"] - (0.05 if n == P else 0.06)) < 0.001, before[n]

          with subtest("data on a replicated pool, spread over the movable OSDs"):
              ceph("osd pool create mvpool 32 32")
              ceph("osd pool set mvpool pg_autoscale_mode off")
              ceph("osd pool set mvpool size 2")
              ceph("osd pool set mvpool min_size 1")
              ceph("osd pool application enable mvpool rados")
              wait_until("PGs clean", lambda: osds_up_clean(5), 600, 15)
              ok(node1, f"cephadm shell -- bash -c 'for i in $(seq 1 {NOBJ}); do head -c 1048576 /dev/urandom > /tmp/o$i; "
                 "rados -p mvpool put obj$i /tmp/o$i; done'")
              names = [f"obj{i}" for i in range(1, NOBJ + 1)]
              md5_before = dict(zip(names, md5s(names)))
              assert len(md5_before) == NOBJ and len(set(md5_before.values())) == NOBJ, md5_before
              pool_id = next(p["pool_id"] for p in jsonq("ceph osd pool ls detail -f json") if p["pool_name"] == "mvpool")
              for n in (P, E, D):
                  pgs = [p for p in pg_stats(f"ceph pg ls-by-osd osd.{n} -f json") if p["pgid"].startswith(f"{pool_id}.")]
                  print(f"osd.{n} holds {len(pgs)} PGs of mvpool")
                  assert pgs, n
              wait_until("PGs clean", lambda: osds_up_clean(5), 600, 15)
              ceph("osd set noout")

          with subtest("stop the movable OSDs on node1"):
              for n in (P, E, D):
                  ok(node1, f"systemctl stop ceph-{fsid}@osd.{n}.service")
              wait_until("P, E and D down", lambda: not any(osd_up(n) for n in (P, E, D)), 300, 10)
              # cephadm's poststop (ceph-volume lvm deactivate) closes the mapping
              wait_until("the dm-crypt mapping closed", lambda: not is_crypt(node1, 2), 60, 5)
              # the daemon cache can be stale: wait until node1's records show none of them running
              wait_until("node1's records of P, E and D not running",
                         lambda: not any((ps_osd("node1", n) or {}).get("status_desc") == "running" for n in (P, E, D)),
                         600, 20)
              for n in (P, E, D):
                  print(f"RESULT node1's record of osd.{n} after the stop: {desc(ps_osd('node1', n, False))}")

          with subtest("writes during the downtime"):
              late = writable_names(NOBJ + 1, 16)
              print(f"RESULT objects written while P, E and D are down: {late}")
              ok(node1, "cephadm shell -- bash -c 'for n in " + " ".join(late) + "; do head -c 1048576 /dev/urandom > /tmp/$n; "
                 "timeout 120 rados -p mvpool put $n /tmp/$n || exit 1; done'")
              md5_before.update(zip(late, md5s(late)))
              names = names + late
              assert len(md5_before) == NOBJ + 16, md5_before

          with subtest("move disks 1, 2 and 3 to node2, no LVM command there"):
              for n in (1, 2, 3):
                  unplug(node1, n)
                  plug(node2, n)
              wait_until("the moved LVs visible on node2",
                         lambda: {e["osd_id"] for e in lvs_osd(node2)} >= {str(P), str(E), str(D)}, 120, 5)
              for n in (P, E, D):
                  assert lv_of(node2, n)["osd_fsid"] == fsids[n], (n, lv_of(node2, n), fsids[n])

          with subtest("osd activate node2 adopts P and E, and refuses D (DB LV missing)"):
              rc, act_out = run(node1, "cephadm shell -- ceph cephadm osd activate node2", 900)
              print(f"RESULT osd activate node2: rc={rc} {act_out.strip()[-600:]}")

              def adopted(n):
                  rec = ps_osd("node2", n)
                  return osd_up(n) and osd_host(n) == "node2" and rec is not None and rec.get("status_desc") == "running"

              try:
                  wait_until(f"osd.{P} and osd.{E} up on node2", lambda: adopted(P) and adopted(E), 600, 15)
              except Exception:
                  raise Exception(f"ADOPTION contract: osd.{P} / osd.{E} not up on node2 within 600 s of `osd activate node2`")
              for n in (P, E):
                  assert osd_dump(n)["uuid"] == fsids[n], (n, osd_dump(n)["uuid"], fsids[n])
              assert is_crypt(node2, 2), "the encrypted OSD is not on dm-crypt on node2"
              assert not is_crypt(node2, 1)
              assert silent_rc(node1, f"cephadm shell -- ceph config-key exists dm-crypt/osd/{fsids[E]}/luks") == 0
              print(f"RESULT osd.{P} and osd.{E} up on node2 with their osd fsids, osd.{E} on dm-crypt")

              # D: its DB LV is on disk 4, which is still on node1
              d_rec = ps_osd("node2", D)
              d_dir = node2.execute(f"test -e /var/lib/ceph/{fsid}/osd.{D}")[0] == 0
              print(f"RESULT osd.{D} on node2: orch ps record {desc(d_rec)}, data dir exists: {d_dir}")
              assert f"osd.{D} not deployed" in act_out and "not found" in act_out, \
                  f"MISSING-DB contract: the output of `osd activate node2` has no 'osd.{D} not deployed ... not found' line"
              assert str(db_uuid) in act_out, f"MISSING-DB contract: the refusal does not name the db LV {db_uuid}"

              def incomplete():
                  h = quiet("ceph health detail")
                  return "CEPHADM_OSD_INCOMPLETE" in h and f"osd.{D}" in h

              wait_until("CEPHADM_OSD_INCOMPLETE naming the refused OSD", incomplete, 180, 15)
              assert d_rec is None, f"MISSING-DB contract: node2 has a record of osd.{D}: {desc(d_rec)}"
              assert not d_dir, f"MISSING-DB contract: node2 has a data dir of osd.{D}"
              print(f"RESULT osd.{D} refused: 'not deployed' in the output, CEPHADM_OSD_INCOMPLETE set, no record, no dir")

          with subtest("CRUSH moved at boot, weight and class unchanged (no hold)"):
              after = {n: crush_state(n) for n in (P, E)}
              print(f"RESULT CRUSH after boot: {after}; before {before}")
              for n in (P, E):
                  assert after[n] == {**before[n], "host": "node2"}, f"CRUSH contract: osd.{n} before {before[n]}, after {after[n]}"

          with subtest("cleanup of node1's records by the serve loop, with no command"):
              def old_gone():
                  ps_host("node2")  # the cleanup needs node2's records to show running: refresh them
                  gone = [n for n in (P, E) if ps_osd("node1", n) is None]
                  print(f"node1 records gone: {gone}")
                  return len(gone) == 2

              try:
                  wait_until("node1's records of P and E removed", old_gone, 600, 30)
              except Exception:
                  print(f"RESULT node1's records after 10 minutes: { {n: desc(ps_osd('node1', n, False)) for n in (P, E, D)} }")
                  raise Exception(f"CLEANUP contract: node1's records of osd.{P} / osd.{E} are still there 10 minutes after "
                                  "they run on node2")
              print(f"RESULT node1 removed/: {removed_entries(node1)}")
              for n in (P, E):
                  assert in_removed(node1, n), f"CLEANUP contract: no removed/ entry of osd.{n} on node1: {removed_entries(node1)}"
                  assert auth_exists(n), f"CLEANUP contract: the auth key of osd.{n} was removed"
                  assert osd_up(n), f"osd.{n} went down with the cleanup"
              rec = ps_osd("node1", D)
              print(f"RESULT node1's record of osd.{D}: {desc(rec)}")
              assert rec is not None, f"node1's record of osd.{D} vanished although it runs nowhere"
              # observation for the service names, not an assertion
              for n in (P, E):
                  print(f"RESULT node2 osd.{n} service_name: {ps_osd('node2', n).get('service_name')}")
              print(f"RESULT orch ls osd: {[s.get('service_name') for s in jsonq('ceph orch ls osd -f json')]}")

          with subtest("D's DB disk arrives, osd activate node2 again"):
              unplug(node1, 4)
              plug(node2, 4)
              wait_until("the DB LV visible on node2",
                         lambda: any(e["type"] == "db" and e["osd_id"] == str(D) for e in lvs_osd(node2)), 120, 5)
              rc, out = run(node1, "cephadm shell -- ceph cephadm osd activate node2", 900)
              print(f"RESULT second osd activate node2: rc={rc} {out.strip()[-600:]}")
              wait_until(f"osd.{D} up on node2", lambda: osd_up(D) and osd_host(D) == "node2", 600, 15)
              assert osd_dump(D)["uuid"] == fsids[D]
              wait_until("CEPHADM_OSD_INCOMPLETE cleared", lambda: "CEPHADM_OSD_INCOMPLETE" not in quiet("ceph health detail"),
                         300, 15)
              try:
                  wait_until(f"node1's record of osd.{D} removed", lambda: ps_osd("node1", D) is None, 600, 30)
              except Exception:
                  raise Exception(f"CLEANUP contract: node1's record of osd.{D} is still there 10 minutes after it runs on node2")
              assert in_removed(node1, D), f"CLEANUP contract: no removed/ entry of osd.{D} on node1"
              assert auth_exists(D), f"the auth key of osd.{D} was removed"
              print(f"RESULT osd.{D} adopted on node2 after its DB disk arrived; node1's record cleaned, key kept")

          with subtest("device health follows the disks"):
              devs = jsonq("ceph device ls -f json")
              for d in devs:
                  print(f"RESULT device ls: devid={d['devid']} location={d.get('location')} daemons={d.get('daemons')}")
              moved_devs = [d for d in devs if "MOVE" in d["devid"]]
              assert len(moved_devs) == 4, moved_devs
              for d in moved_devs:
                  assert {f"osd.{n}" for n in (P, E, D)} & set(d["daemons"]), d
                  assert {l["host"] for l in d["location"]} == {"node2"}, f"device ls: {d['devid']} is not located on node2: {d}"

          with subtest("all PGs active+clean, data survived"):
              wait_until("PGs clean", lambda: osds_up_clean(5), 1200, 20)
              md5_after = dict(zip(names, md5s(names)))
              print(f"RESULT md5 of {len(names)} objects: same={md5_after == md5_before}")
              assert md5_after == md5_before
              time.sleep(2)  # stamps have a resolution of 1 s
              requested = node1.succeed("date -u +%Y-%m-%dT%H:%M:%S").strip()
              ceph("osd pool deep-scrub mvpool")

              def scrubbed():
                  stats = pg_stats("ceph pg ls-by-pool mvpool -f json")
                  return len(stats) == 32 and all(p["last_deep_scrub_stamp"][:19] >= requested for p in stats)

              wait_until("deep scrub of every mvpool PG", scrubbed, 1200, 20)
              inconsistent = jsonq("rados list-inconsistent-pg mvpool")
              print(f"RESULT deep scrub of mvpool: inconsistent PGs {inconsistent}")
              assert inconsistent == [], inconsistent

          with subtest("host node2 crashes, the disks move back to node1"):
              left = ps_host("node1")
              assert not {P, E, D} & set(left), f"node1 still has records of {sorted({P, E, D} & set(left))}"
              node2.crash()
              for n in (1, 2, 3, 4):
                  plug(node1, n)
              try:
                  wait_until("P, E and D down in the osdmap", lambda: not any(osd_up(n) for n in (P, E, D)), 600, 15)
              except Exception:
                  raise Exception("osds of the crashed node2 are not marked down within 10 min (mon_osd_min_down_reporters)")
              wait_until("node2 offline in orch host ls", lambda: host_offline("node2"), 600, 15)
              rc, out = run(node1, "cephadm shell -- ceph cephadm osd activate node1", 900)
              print(f"RESULT osd activate node1: rc={rc} {out.strip()[-600:]}")

              def on_node1():
                  return all(osd_up(n) and osd_host(n) == "node1" for n in (P, E, D))

              wait_until("P, E and D up on node1", on_node1, 600, 15)
              for n in (P, E, D):
                  assert osd_dump(n)["uuid"] == fsids[n], (n, osd_dump(n)["uuid"], fsids[n])
              assert is_crypt(node1, 2), "the encrypted OSD is not on dm-crypt on node1"
              print(f"RESULT osd.{P}, osd.{E} and osd.{D} adopted on node1 while node2 is offline")
              try:
                  wait_until("node2's cached records of P, E and D dropped",
                             lambda: not {P, E, D} & set(ps_host("node2", False)), 600, 30)
              except Exception:
                  print(f"RESULT node2's cached records: { {n: desc(ps_osd('node2', n, False)) for n in (P, E, D)} }")
                  raise Exception("OFFLINE-FORGET contract: node2's cached records of P, E and D are not dropped while it is offline")

          with subtest("node2 returns, its stale records are removed for real"):
              node2.start()
              node2.wait_for_unit("multi-user.target")
              wait_until("node2 online in orch host ls", lambda: not host_offline("node2"), 600, 15)

              def node2_clean():
                  recs = ps_host("node2")
                  print(f"node2 records: { {n: desc(r) for n, r in recs.items()} }, removed/: {removed_entries(node2)}")
                  return not {P, E, D} & set(recs) and all(in_removed(node2, n) for n in (P, E, D))

              try:
                  wait_until("node2's stale records of P, E and D removed", node2_clean, 600, 30)
              except Exception:
                  raise Exception("OFFLINE-FORGET contract: node2's stale records of P, E and D are not removed within 10 "
                                  "minutes of its return")
              for n in (P, E, D):
                  assert auth_exists(n), f"the auth key of osd.{n} was removed"
                  assert osd_up(n) and osd_host(n) == "node1", (n, osd_host(n))
              wait_until("PGs clean", lambda: osds_up_clean(5), 1200, 20)
              md5_end = dict(zip(names, md5s(names)))
              print(f"RESULT md5 of {len(names)} objects after node2's return: same={md5_end == md5_before}")
              assert md5_end == md5_before
      except Exception:
          diagnostics()
          raise
    '';
}
