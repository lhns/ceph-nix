# VM test for the native contract that a disk-move tool relies on: an OSD whose disk is moved from cephadm host A to host
# B is activated on B by `ceph cephadm osd activate B`, with the same id, fsid, key and data, and CRUSH keeps it under A
# until an explicit `osd crush move`. Two nodes on the nixos-cloudinit base, as in ceph-host.nix.
# The moved OSDs are created from named OSD specs (LV tag ceph.osdspec_affinity set), one of them encrypted: Ceph 21.2.2
# skips those in `osd activate` (ceph/ceph#69247, our patch 0064 on Umbrella; Tentacle never had the bug), so on Umbrella
# without the patch this test fails at the activation assertion. The disks are qcow2 images that QEMU hot-unplugs on
# node1 and hot-plugs on node2.
# Asserted: the LV tags (affinity), the dm-crypt mapping closed on A's stop and open on B, the daemons deployed on B with the
# same osd fsids while A's old record still exists (encrypted OSD) or was removed with `cephadm rm-daemon` (plain OSD:
# its key survives), a non-default CRUSH weight and device class kept,
# CRUSH held on A with osd_crush_update_on_start=false until `osd crush move`, a stopped record on A that cephadm does not
# clean up by itself (so the tool's rm-daemon step stays necessary), object checksums and a clean deep scrub after the move.
# Not part of the move contract: the LUKS key of an encrypted OSD lives in the mon config-key dm-crypt/osd/<fsid>/luks, so
# the disk carries no key; the test only checks that it exists.
#
# Slow (about 25 to 40 minutes, 2 GB image), so it is a package run by .github/workflows/vm-tests.yml, not a check.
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
      IMG = {n: node1.state_dir.parent / f"move{n}.qcow2" for n in (1, 2)}
      DISK = {n: f"/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_MOVE{n}" for n in (1, 2)}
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
          for c in ["health detail", "orch ps", "osd tree", "log last 100 cephadm"]:
              run(node1, f"cephadm shell -- ceph {c}", 600)
          for m in hosts:
              run(m, "systemctl list-units 'ceph*' --all --no-pager")
              run(m, "journalctl -u 'ceph*' --no-pager -n 150")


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
      LV_KEYS = ("osd_id", "osd_fsid", "osdspec_affinity", "encrypted")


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
          found = [e for e in lvs_osd(m) if e["osd_id"] == str(osd)]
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


      def ps_osd(host, n):
          ps = jsonq(f"ceph orch ps {host} --refresh -f json")
          return next((d for d in ps if d["daemon_type"] == "osd" and d["daemon_id"] == str(n)), None)


      def auth_exists(n):
          return silent_rc(node1, f"cephadm shell -- ceph auth get osd.{n}") == 0


      def is_crypt(m, osd):
          return "crypt" in m.succeed(f"lsblk -nro TYPE {DISK[disk_of[osd]]}").split()


      def pg_stats(cmd):
          d = jsonq(cmd)
          return d if isinstance(d, list) else d.get("pg_stats", [])


      def spec_yaml(sid, path, encrypted):
          lines = ["service_type: osd", f"service_id: {sid}", "placement:", "  hosts: [node1]", "spec:",
                   "  data_devices:", f"    paths: [{path}]"]
          if encrypted:
              lines.append("  encrypted: true")
          return "\n".join(lines)


      def md5s():
          out = quiet(f"bash -c 'for i in $(seq 1 {NOBJ}); do rados -p mvpool get obj$i - | md5sum; done'")
          return [line.split()[0] for line in out.splitlines()]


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

          with subtest("host add and the stay-put OSDs (unnamed)"):
              cpub = node1.succeed("cat /etc/ceph/ceph.pub").strip()
              node2.succeed(f"mkdir -p /root/.ssh && echo '{cpub}' >> /root/.ssh/authorized_keys")
              ceph(f"orch host add node2 {ip2}")
              ceph(f"orch daemon add osd node1:{dev(node1, 'N1STAY')}")
              ceph(f"orch daemon add osd node2:{dev(node2, 'N2STAY')}")
              wait_healthy(2)

          with subtest("the movable OSDs from named specs, on node1 only"):
              for n in (1, 2):
                  plug(node1, n)
              paths = {n: node1.succeed(f"readlink -f {DISK[n]}").strip() for n in (1, 2)}
              wait_until("the movable disks in the inventory",
                         lambda: all(p in ceph("orch device ls node1 --refresh") for p in paths.values()), 300, 15)
              # placement node1 only: a spec that also covered node2 could adopt the moved OSD and hide the bug
              for sid, n, enc in [("mvplain", 1, False), ("mvenc", 2, True)]:
                  node1.succeed(f"cat > /var/tmp/{sid}.yaml <<'EOF'\n{spec_yaml(sid, paths[n], enc)}\nEOF")
                  ok(node1, f"cephadm shell -m /var/tmp:/hostvar -- ceph orch apply -i /hostvar/{sid}.yaml")
              wait_until("4 OSDs", lambda: len(jsonq("ceph osd ls -f json")) == 4, 900, 15)
              wait_healthy(4)
              # production keeps OSD services unmanaged
              for sid in ("mvplain", "mvenc"):
                  ceph(f"orch set-unmanaged osd.{sid}")
              lvs = lvs_osd(node1)
              print(f"RESULT LV tags on node1: {lvs}")
              plain_lv = next(e for e in lvs if e["osdspec_affinity"] == "mvplain")
              enc_lv = next(e for e in lvs if e["osdspec_affinity"] == "mvenc")
              P, E = int(plain_lv["osd_id"]), int(enc_lv["osd_id"])
              disk_of = {P: 1, E: 2}
              assert plain_lv["encrypted"] != "1" and enc_lv["encrypted"] == "1", (plain_lv, enc_lv)
              assert is_crypt(node1, E) and not is_crypt(node1, P)
              print(f"RESULT movable OSDs: plain osd.{P} (affinity mvplain), encrypted osd.{E} (affinity mvenc)")
              movable = {P: plain_lv, E: enc_lv}
              fsids = {n: lv["osd_fsid"] for n, lv in movable.items()}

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
              wait_until("PGs clean", lambda: osds_up_clean(4), 600, 15)
              ok(node1, f"cephadm shell -- bash -c 'for i in $(seq 1 {NOBJ}); do head -c 1048576 /dev/urandom > /tmp/o$i; "
                 "rados -p mvpool put obj$i /tmp/o$i; done'")
              md5_before = md5s()
              assert len(md5_before) == NOBJ and len(set(md5_before)) == NOBJ, md5_before
              pool_id = next(p["pool_id"] for p in jsonq("ceph osd pool ls detail -f json") if p["pool_name"] == "mvpool")
              for n in (P, E):
                  pgs = [p for p in pg_stats(f"ceph pg ls-by-osd osd.{n} -f json") if p["pgid"].startswith(f"{pool_id}.")]
                  print(f"osd.{n} holds {len(pgs)} PGs of mvpool")
                  assert pgs, n
              wait_until("PGs clean", lambda: osds_up_clean(4), 600, 15)

          with subtest("hold: noout and no CRUSH update at boot"):
              ceph("osd set noout")
              for n in (P, E):
                  ceph(f"config set osd.{n} osd_crush_update_on_start false")

          with subtest("stop the movable OSDs on node1"):
              for n in (P, E):
                  ok(node1, f"systemctl stop ceph-{fsid}@osd.{n}.service")
              wait_until("both OSDs down", lambda: not osd_up(P) and not osd_up(E), 300, 10)
              # cephadm's poststop (ceph-volume lvm deactivate) closes the mapping
              wait_until("the dm-crypt mapping closed", lambda: not is_crypt(node1, E), 60, 5)
              for n in (P, E):
                  ok(node1, f"vgchange -an {movable[n]['vg']}")

          with subtest("old daemon records on node1"):
              # plain OSD: the tool's rm-daemon step, the key stays
              ok(node1, f"cephadm rm-daemon --name osd.{P} --fsid {fsid} --force")
              wait_until(f"osd.{P} gone from node1's orch ps", lambda: ps_osd("node1", P) is None, 300, 15)
              assert auth_exists(P), "auth key of the plain OSD was removed"
              # encrypted OSD: A's record stays for now
              rec = ps_osd("node1", E)
              print(f"RESULT node1's record of osd.{E} before the move: {rec and (rec.get('status_desc'), rec.get('status'))}")
              assert rec is not None, "record of the encrypted OSD vanished by itself"

          with subtest("move the disks"):
              for n in (1, 2):
                  unplug(node1, n)
                  plug(node2, n)
              node2.succeed("pvscan --cache")
              for n in (P, E):
                  # a host that uses an LVM devices file does not know the new disk; harmless where it is not in use
                  run(node2, f"lvmdevices --adddev {DISK[disk_of[n]]}")
                  ok(node2, f"vgchange -ay {movable[n]['vg']}")
              moved = {n: lv_of(node2, n) for n in (P, E)}
              for n in (P, E):
                  assert moved[n]["osd_fsid"] == fsids[n], (moved[n], fsids[n])

          with subtest("osd activate on node2 deploys both OSDs (ceph/ceph#69247)"):
              rc, out = run(node1, "cephadm shell -- ceph cephadm osd activate node2", 900)
              print(f"RESULT osd activate node2: rc={rc} {out.strip()[-400:]}")
              # unpatched Umbrella also returns 0 ("Created no osd(s)"), so the wait below is what fails first
              assert rc == 0, f"osd activate node2 failed: rc={rc} {out.strip()[-400:]}"

              def activated():
                  return all(osd_up(n) and ps_osd("node2", n) is not None for n in (P, E))

              try:
                  wait_until("osd.%d and osd.%d deployed on node2 and up" % (P, E), activated, 600, 15)
              except Exception:
                  raise Exception("osd activate skipped the named-spec OSD (ceph/ceph#69247 missing?): "
                                  f"osd.{P} / osd.{E} not deployed on node2 after 600 s")
              for n in (P, E):
                  assert osd_dump(n)["uuid"] == fsids[n] == moved[n]["osd_fsid"], (n, osd_dump(n)["uuid"], fsids[n])
              assert is_crypt(node2, E), "the encrypted OSD is not on dm-crypt on node2"
              assert not is_crypt(node2, P)
              assert silent_rc(node1, f"cephadm shell -- ceph config-key exists dm-crypt/osd/{fsids[E]}/luks") == 0
              print(f"RESULT osd.{P} and osd.{E} up on node2 with their osd fsids, osd.{E} on dm-crypt")

          with subtest("hold: CRUSH still says node1 while the daemons run on node2"):
              for n in (P, E):
                  host_of = jsonq(f"ceph osd metadata {n} -f json")["hostname"]
                  state = crush_state(n)
                  print(f"RESULT osd.{n}: daemon host {host_of}, CRUSH {state}")
                  assert host_of == "node2" and state["host"] == "node1", (host_of, state)

          with subtest("the stopped record of the encrypted OSD stays on node1"):
              rec = ps_osd("node1", E)
              print(f"RESULT node1's record of osd.{E} after activation: {rec}")
              time.sleep(120)  # at least one serve-loop pass of cephadm's _check_for_moved_osds
              rec = ps_osd("node1", E)
              print(f"RESULT node1's record of osd.{E} after 2 minutes: {rec}")
              if rec is None or rec.get("status_desc") != "stopped":
                  raise Exception(f"unexpected record of osd.{E} on node1: {rec} (expected status_desc stopped)")
              # only an error-state duplicate is removed by cephadm: the tool's rm-daemon step stays necessary
              ok(node1, f"cephadm rm-daemon --name osd.{E} --fsid {fsid} --force")
              wait_until(f"osd.{E} gone from node1's orch ps", lambda: ps_osd("node1", E) is None, 300, 15)
              assert osd_up(E), f"osd.{E} went down with the old record"
              assert auth_exists(E), "auth key of the encrypted OSD was removed"
              assert ps_osd("node2", E) is not None

          with subtest("all PGs active+clean"):
              wait_until("PGs clean", lambda: osds_up_clean(4), 1200, 20)

          with subtest("crush move, then the weight and class are the ones before the move"):
              for n in (P, E):
                  ceph(f"osd crush move osd.{n} host=node2")
              after = {n: crush_state(n) for n in (P, E)}
              print(f"RESULT CRUSH after: {after}")
              for n in (P, E):
                  assert after[n] == {**before[n], "host": "node2"}, (before[n], after[n])
              for n in (P, E):
                  ceph(f"config rm osd.{n} osd_crush_update_on_start")
              ceph("osd unset noout")

          with subtest("data survived the move"):
              wait_healthy(4)
              md5_after = md5s()
              print(f"RESULT md5 of {NOBJ} objects: same={md5_after == md5_before}")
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
      except Exception:
          diagnostics()
          raise
    '';
}
