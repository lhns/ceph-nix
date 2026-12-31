# TEMPORARY feasibility spike for the osd-move VM test: move one disk image between two running VMs by QEMU hot-unplug
# on node1 and hot-plug of the same file on node2 (virtio-scsi controller, scsi-hd hot-added with an explicit id).
{ pkgs }:
let
  qemuImg = "${pkgs.qemu_kvm}/bin/qemu-img";
  node = {
    virtualisation.qemu.options = [ "-device virtio-scsi-pci,id=scsi0" ];
    environment.systemPackages = [ pkgs.lvm2 ];
  };
in
pkgs.testers.runNixOSTest {
  name = "disk-move-spike";
  nodes.node1 = node;
  nodes.node2 = node;
  testScript = ''
    import subprocess

    img = node1.state_dir.parent / "move1.qcow2"
    subprocess.run(["${qemuImg}", "create", "-f", "qcow2", str(img), "1G"], check=True)
    start_all()
    node1.wait_for_unit("multi-user.target")
    node2.wait_for_unit("multi-user.target")

    def hmp(m, cmd):
        out = m.send_monitor_command(cmd)
        print(f"[{m.name}] (qemu) {cmd}\n{out}")
        return out

    disk = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_MOVE1"
    with subtest("hot-plug on node1, LVM and data"):
        hmp(node1, f"drive_add 0 if=none,id=mv1,file={img},format=qcow2")
        hmp(node1, "device_add scsi-hd,bus=scsi0.0,drive=mv1,id=mv1dev,serial=MOVE1")
        node1.wait_until_succeeds(f"test -b {disk}", timeout=60)
        node1.succeed(f"pvcreate {disk} && vgcreate vgmv {disk} && lvcreate -y -L 200M -n lv vgmv")
        node1.succeed("dd if=/dev/urandom of=/dev/vgmv/lv bs=1M count=200 oflag=direct status=none")
        md5 = node1.succeed("md5sum < /dev/vgmv/lv").strip()
        node1.succeed("vgchange -an vgmv")

    with subtest("hot-unplug on node1"):
        hmp(node1, "device_del mv1dev")
        evt = node1.wait_for_qmp_event(lambda e: e["event"] == "DEVICE_DELETED" and e["data"].get("device") == "mv1dev", timeout=120)
        print(f"node1 event: {evt}")
        hmp(node1, "drive_del mv1")
        hmp(node1, "info block")
        node1.wait_until_fails(f"test -b {disk}", timeout=60)

    with subtest("hot-plug on node2, same data"):
        hmp(node2, f"drive_add 0 if=none,id=mv1,file={img},format=qcow2")
        hmp(node2, "device_add scsi-hd,bus=scsi0.0,drive=mv1,id=mv1dev,serial=MOVE1")
        hmp(node2, "info block")
        node2.wait_until_succeeds(f"test -b {disk}", timeout=60)
        node2.succeed("vgchange -ay vgmv")
        got = node2.succeed("md5sum < /dev/vgmv/lv").strip()
        print(f"RESULT md5 node1 {md5} node2 {got}")
        assert got == md5, (md5, got)
  '';
}
