# ceph-nix

Ceph built from source with Nix, for hosts without x86-64-v3 (AVX2):

- an OCI image that tracks `quay.io/ceph/ceph` (what is and is not verified: [below](#verified)), for cephadm and Rook;
- a NixOS module for Ceph hosts managed by cephadm with that image;
- a NixOS module for the build host and its binary cache.

Work in progress. Decisions are in [`docs/adr/`](docs/adr). The ceph-csi counterpart is
[lhns/ceph-csi-x86-64-v2](https://github.com/lhns/ceph-csi-x86-64-v2). Drafted, not yet filed upstream bug reports:
[`docs/upstream-reports.md`](docs/upstream-reports.md).

## Verified

"Verified" means CI runs it on every image change (`ceph.yml`, `vm-tests.yml`), for both tracks unless noted.

- File trees, python distributions and linkage against upstream's image (`tests/parity.sh`), with the allowlist and
  the build deviations of [ADR 0002](docs/adr/0002-parity-with-the-upstream-image.md); tcmalloc heap commands and
  `osd_memory_target` autotuning.
- NixOS VM tests on a CPU without AVX2 (`.#test-ceph-host`): RBD, CephFS, erasure-coded pools, RGW with S3, NFS,
  iSCSI, the dashboard API, the rbd-mirror and cephfs-mirror daemons, the exporter, and a reboot.
- OSD-path VM tests on one VM with BlueStore OSDs: the PG-merge race fix (`.#test-pg-merge-race`, ADR 0020) and an
  EC 2+2 pool with `allow_ec_optimizations` (`.#test-ec-optimized`: partial overwrites, a self-managed snapshot and
  its trim, CLS calls while OSDs are marked down, a deep scrub, every object compared with what was written).
  `.#test-pg-split-race`: the `_finish_splits` abort and its fix (patch 0036), splits and merges while an OSD comes
  in, with the race window widened by a test hook that only a test build of Ceph has (`ceph-<track>-split-hook`, ADR 0022). `.#test-crc32c-no-pclmul`: a mon, a mgr and two OSDs on qemu's
  default CPU model with SSE 4.2 and AVX2 but no PCLMULQDQ (as a Proxmox VE guest may have it), crc32c on every
  buffer alignment and objects written and read back (patch 0038). `.#test-mgr-mapcache-leak`: a 256-PG pool under writes with
  prometheus collecting every 5 s; the active mgr's memory must not grow (upstream #73338: patch 0040 until 21.2.0, in 21.2.1). `.#test-ec-coroutine-leak-umbrella`: 40000 CLS calls on an optimized EC pool (missing and existing
  objects) and on a plain EC pool as control; the OSDs' tcmalloc in use must not grow (patch 0031). `.#test-mds-trim-throttle-umbrella`: an MDS with a 64-dentry trim threshold and 3000 files, then `cache drop`; the MDS must stay up and count the throttle (patch 0043). `.#test-ec-write-truncate`: one client op with a write and an unaligned truncate on an EC pool without
  `allow_ec_optimizations`, 14 cases against the expected bytes, with a replicated control (patch 0044). `.#test-mon-routed-eperm`: three cephx mons, the leader stopped and resumed 4 times under snap create/remove loops of a `profile rbd` and an `allow *` client on a peon; a pool op re-sent after an election must not get EPERM (patch 0059).
- `tests/cephadm.sh`: a cephadm cluster on the image, the functional checks on real mounts.
- Upgrades: upstream v20.2.5 to ours (`upgrade.sh`), ours Tentacle to Umbrella (`migrate`), and the same between
  upstream's images (`migrate-control`) as the reference; the data written before (an EC pool, an optimized EC pool,
  RBD, CephFS, NFS) is read back after.
- CPU negative control: upstream's image is refused on an Ivy Bridge CPU model and runs on Haswell; ours runs on both,
  and on Nehalem (no AVX, no PCLMULQDQ), each with Ceph's dispatched crc32c checked on every buffer alignment
  (`tests/cpu.sh`, `tests/crc32c.py`).
  Ours declares x86-64-v2 in its label `CEPH_MIN_X86_64_ISA_LEVEL`, which cephadm's upgrade check uses (patch 0039).
- ceph-csi's acceptance e2e on Rook with the image; Trivy: CRITICAL findings with a fix fail the build
  ([ADR 0006](docs/adr/0006-test-strategy.md)).

Not verified:

- Replication through rbd-mirror and cephfs-mirror: only that the daemons run.
- Multi-host failure drills (node loss, network partitions).
- Performance: no benchmarks against upstream's image.
- Real Ivy Bridge hardware: the CPU tests use qemu and masked KVM CPUs.
- The NixOS-host leg of a migration from an unpatched (upstream) cephadm, i.e. the `keepUnits` backstop of the module:
  CI runs the upgrade on a plain Ubuntu host only.
- The negative-control CPU test uses upstream's Umbrella image for both tracks (the known x86-64-v3 image).
- Known hazard: do not mount this cluster's own NFS (Ganesha) exports with the kernel client on its OSD hosts.
  cephadm mounts the host's `/` at `/rootfs` in every OSD container, so an OSD started while such a mount exists holds
  a copy of it. If all OSDs then restart at once (`ceph orch restart osd`), an exiting OSD's NFS client teardown
  (DESTROY_CLIENTID) waits on Ganesha, which waits on a RADOS write (its `rec-*` recovery object) to a PG that stays
  down until that OSD returns; the OSD container hangs in D state. With `min_size 2` pools (the production default
  for size 3) we did not reproduce it (0/3, against 2/3 with size 2 and `min_size 1`); upstream's image has the same
  mechanism. CI keeps such a mount across the upgrade with size 3/`min_size 2` pools (`tests/upgrade.sh`).
- The Trivy scan sees language packages (Python, Go, Rust) but not the Nix-built native libraries: there is no OS
  package database in the image.

## Ceph host

`nixosModules.ceph-host` makes a NixOS machine a Ceph host run by cephadm (see
[ADR 0004](docs/adr/0004-ceph-on-nixos-via-cephadm.md)): podman, LVM, chrony, a patched cephadm, a writable
`/etc/systemd/system` overlay, the FHS paths cephadm needs, SSH for the orchestrator, and a `firewall-cmd` shim through
which cephadm opens its daemons' ports in the NixOS firewall ([ADR 0021](docs/adr/0021-cephadm-ports-through-a-firewalld-shim.md)).
Compose it with your own base (it does not bring networking, a bootloader or users).

cephadm opens the ports it announces (dashboard, exporters, monitoring, NFS, ...) to `firewall.clusterSource` only, and
records them in each daemon's `unit.meta`, from which the set is rebuilt at boot. The firewall needs the nftables
backend. What clients outside that source reach is yours to declare in `networking.firewall`: at least the mon ports and
the 6800-7300 range, and NFS 2049 on NFS hosts. cephadm's `--add-service` for an undeclared one only warns in the
journal (tag `cephadm-firewall`).

`client.enable` (default true) also puts the CLI tools on the host: `ceph`, `rados`, `rbd`, `osdmaptool`, `crushtool`,
`monmaptool` and `mount.ceph` (for `fileSystems` of type `ceph` too), from `packages.x86_64-linux.ceph-client-tentacle` or
`-umbrella`. That is the image's Ceph build (no second build), without the daemons, the mgr and their python. Keyrings
and `/etc/ceph` are yours. The test is `nix build .#test-ceph-client`.

```nix
{
  imports = [ ceph-nix.nixosModules.ceph-host ];
  services.ceph-host = {
    enable = true;
    orchestratorKeys = [ "ssh-ed25519 AAAA... cluster" ]; # allowed to log in as root
    image = "ghcr.io/lhns/ceph-nix:...";      # required: pin by digest, same Ceph release as the host's cephadm
    cephadmPackage = ceph-nix.packages.x86_64-linux.cephadm-tentacle.host; # required: cephadm-umbrella.host for Umbrella
    client.package = ceph-nix.packages.x86_64-linux.ceph-client-tentacle; # required: ceph-client-umbrella for Umbrella
    # clientKernelModules = true;           # rbd/ceph kernel modules, for hosts that map or mount
    firewall.clusterSource = "192.0.2.0/24"; # required: the cluster network, allowed to reach cephadm's ports
  };
  networking.nftables.enable = true;
  networking.firewall.allowedTCPPorts = [ 3300 6789 ]; # mon, for clients
  networking.firewall.allowedTCPPortRanges = [ { from = 6800; to = 7300; } ]; # osd, mgr, mds
}
```

Bootstrap, on the first host:

```sh
cephadm bootstrap --mon-ip <ip>       # uses the image from services.ceph-host.image ($CEPHADM_IMAGE)
ssh-copy-id -f -i /etc/ceph/ceph.pub root@<other-host>  # or add ceph.pub to its orchestratorKeys
ceph orch host add <other-host> <ip>
ceph orch daemon add osd <host>:/dev/<disk>  # or: ceph orch apply osd --all-available-devices
```

Not supported: `system.etc.overlay.enable`. The VM test is `nix build .#test-ceph-host` (about 42 minutes for Tentacle, 52 for Umbrella with `-umbrella`): cephadm on NixOS with our image on a CPU without
AVX2, with `.#test-ceph-cpu` as negative control (upstream's image cannot start there).

## Disk locate LED

`ceph orch device light on|off <devid>` (and the dashboard's identify button) runs, on the disk's host,
`cephadm shell -- <mgr/cephadm/blink_device_light_cmd>` in a short-lived container of this image. Ceph's default command
is `lsmcli local-disk-ident-led-on`, which most SATA disks do not support. The image ships
`/usr/libexec/ceph-nix/device-light`, which tries `lsmcli` first and, for `ident` on a disk that does not support it,
blinks the drive's activity LED by reading it in bursts (`/usr/libexec/ceph-nix/blink-disk`; read-only). That loop has to
outlive cephadm's container, so it runs as a cephadm-managed container service `container.blink-<id>-<n>` on the host.
`fault` is native only.

Set the command template once per cluster (new or migrated; the key lives in the mon store, not in the image):

```sh
cephadm shell -- /usr/libexec/ceph-nix/device-light install
# or: ceph config-key set mgr/cephadm/blink_device_light_cmd \
#   "/usr/libexec/ceph-nix/device-light {{ 'on' if on else 'off' }} {{ ident_fault }} '{{ path or dev }}'"
```

Run by hand, in `cephadm shell` on the disk's host:

```sh
device-light on|off ident|fault TARGET [--minutes N]
device-light off --all [HOST]
```

- TARGET is a block device or a link to one (`/dev/disk/by-path/...`, `/dev/disk/by-id/...`, `/dev/mapper/x`,
  `/dev/sdX`, `/dev/dm-N`) or a bare kernel name (`sda`; cephadm passes that when it knows no by-path link). A partition,
  LV, Open CAS or md device is the one disk below it; a multipath disk is its map, and `lsmcli` gets the legs, one success
  is enough. A device over several disks is refused.
- The blinker names its disk by a `/dev/disk/by-id` link, never by a kernel name: it opens the link at every burst, so a
  disk that gets another name is followed, and one that is gone is noticed (it stays idle, logging once). A disk without
  such link, and NVMe (no activity LED), get no fallback.
- It stops blinking after `--minutes N` (1 to 1440, default 30; the container stays up, idle, so cephadm sees no failed
  daemon). `on` again replaces the blinker and restarts the window. The command template can carry the option
  (`device-light install --minutes 60`) once every host runs this image; the dashboard's button passes none.
  A native `lsmcli` LED has no timer: it stays on until `off`.
- `off` removes the blinker of that disk (also when the disk is gone, then by the TARGET it was started with).
  `off --all` removes every blinker on a host: the way out when the disk is gone or the CLI below does not work.

The fallback needs a working `ceph` CLI inside `cephadm shell` on that host, i.e. an admin keyring there (hosts with the
`_admin` label have one). Without it, `on` and `off` fail without changing anything (exit 1, naming `off --all`) rather
than guess that no blinker exists. `device-light` reads cephadm's state from the mon store (a `config-key` dump), and
sends `ceph orch apply` and `rm` without waiting: the mgr runs its module commands one at a time, so they cannot complete
while the `device light` command that runs `device-light` is still going. The blinker starts (or stops) a few seconds
after `device light` returns (`ceph orch ls container`).

Before an image change (upgrade or rollback) no light may be on: `ceph device ls-lights` empty and
`ceph orch ls container` without `container.blink-*`. The command template and the blinker specs point into this image,
so the order matters. To go back to upstream's image: (1) `ceph device light off <devid>` for every lit device, then
`device-light off --all <host>` for every host, while our image is still running (the blinker specs pin our image;
upstream's would restart-loop on the missing `blink-disk` entrypoint), and wait until `ceph orch ls container` shows no
`container.blink-*`; (2) `ceph config-key rm mgr/cephadm/blink_device_light_cmd` (and any
`mgr/cephadm/<host>/blink_device_light_cmd`), because after the switch `/usr/libexec/ceph-nix/device-light` does not
exist and every `ceph device light` would fail; (3) change the image. After moving to our image, run
`device-light install` again.

## OpenCAS

Open CAS comes from [lhns/opencas-nix](https://github.com/lhns/opencas-nix): hosts import its
`nixosModules.opencas` directly. This flake uses it only in the ceph-host VM test, which runs OSDs on a cache device
([ADR 0012](docs/adr/0012-opencas-only-for-tests.md)).

## Tracks

- Tentacle (20.2.x): nixpkgs' Ceph scope with our overrides ([`nix/pkgs/ceph`](nix/pkgs/ceph/default.nix)),
  `.#ceph-image-tentacle` (also `.#ceph-tentacle`).
- Umbrella (21.2.2): the same scope with the source bumped, `.#ceph-image` (also `.#ceph-image-umbrella`,
  `.#ceph-umbrella`, `.#test-ceph-cpu-umbrella`, `.#test-ceph-host-umbrella`).

Neither is in cache.nixos.org. A cold from-source build takes about 2 h per track on a GitHub-hosted runner; CI builds each track
once per derivation and keeps the result in the Actions cache
([ADR 0011](docs/adr/0011-both-tracks-built-with-shared-overrides.md)). CI tests both tracks the same way and the
migration from one to the other.

Both tracks patch the Ceph source: upstream fixes the release lacks and fixes of our own, each with its reason and
drop condition in [ADR 0015](docs/adr/0015-carry-upstream-backports-on-tentacle.md) (and ADR 0014, 0017). So the image
differs from upstream's in those fixes; each release lists the patches it has.

### Upgrading and migrating

A cluster on upstream's `quay.io/ceph/ceph` moves to this image in two `ceph orch upgrade` steps, each tested in CI
(`tests/upgrade.sh`, `migrate`, `migrate-control`). Set `services.ceph-host.image` and `services.ceph-host.cephadmPackage`
(the target track's `cephadm-tentacle.host` or `cephadm-umbrella.host`) to the target release first, and pin images by digest:

1. Upstream v20.2.5 to ours v20.2.5: `ceph orch upgrade start --image ghcr.io/lhns/ceph-nix@sha256:<v20.2.5 digest>`.
   Same version, so only the container changes; wait for `ceph orch upgrade status` to finish and for HEALTH_OK.
   On an older 20.2.x, upgrade to upstream's v20.2.5 first: only the same-version switch is tested.
2. Ours v20.2.5 to ours v21.2.2: `ceph orch upgrade start --image ghcr.io/lhns/ceph-nix@sha256:<v21.2.2 digest>`,
   then the NFS grace step below for each NFS cluster. Upstream v20.2.5 to upstream v21.2.2 behaves the same way.

Afterwards `ceph versions` shows one version (the old rgw daemon can stay listed for a few minutes) and the
`AUTH_INSECURE_KEYS_*` warnings that cephadm's Tentacle upgrade leaves may remain until the old-style keys are gone.
`CEPHADM_STRAY_DAEMON` naming `nfs-ganesha.nfs.<rank>` is expected on upstream's 21.2.x images; ours has the fix (patch
0041; `tests/lib.sh`; [report](docs/upstream-reports.md)).

#### NFS grace step (20.2.5 -> 21.2.x)

`ceph orch upgrade` works, but NFS exports stay in their grace period afterwards (opens and reads hang; health stays
OK). Upstream's images do the same. `tests/upgrade.sh` runs this step on the migration legs (`NFS_STALE_GRACE=1`) and
fails if the stale key is absent, so the step is required today and CI tells us when it becomes obsolete. Ganesha 5.9
(Tentacle) is in the grace table under cephadm's nodeid `0`, Ganesha 9.16 (Umbrella) under `node0`: it prepends `node`
to a numeric nodeid. The 5.9 daemon requests grace under `0` when it stops, and no daemon ever lifts it. Once the nfs
daemons run 21.2.x, run this in `cephadm shell` for each NFS cluster (`ceph nfs cluster ls`):

```sh
c=<cluster id>
ganesha-rados-grace --pool .nfs --ns $c dump    # stale: "0  NE"; live: "node0  E"
keys=$(rados -p .nfs -N $c listomapkeys grace)
stale=$(for k in $keys; do if grep -qx "node$k" <<<"$keys"; then echo "$k"; fi; done)   # "0" next to "node0"
for k in $stale; do rados -p .nfs -N $c rmomapkey grace $k; done
for k in $stale; do ganesha-rados-grace --pool .nfs --ns $c start $k; done
ganesha-rados-grace --pool .nfs --ns $c dump    # within a minute: rec=0, no N
```

`rados` removes the old keys because 21.2.x's `ganesha-rados-grace` can't name them: it turns `0` into `node0`, so
`ganesha-rados-grace remove 0` removes the live daemon's key. If you ran that, `ganesha-rados-grace add 0` puts it
back. Removing a key does not end the grace period by itself. `start` sets need-grace on the live `node<k>` keys,
and the daemons lift it themselves, which ends the period. Exports, data and the daemons are not touched, and
nothing is restarted. The CI legs keep one client mount across the upgrade and make a fresh mount after it.

## Releases

Each Ceph release line is published as `ghcr.io/lhns/ceph-nix:v<ceph version>-<n>` (e.g. `v20.2.5-1`) and as a
GitHub release with the same tag, whose notes give the manifest digest, the config digest, the `flake.lock` revision
of nixpkgs, the companion versions and the Ceph source patches applied, with what changed since the previous release
([ADR 0018](docs/adr/0018-patch-tracking.md)). A tag is never moved; `<n>` goes up when the image changes
(for example a new nixpkgs revision with a security fix). Pin by digest, as in `services.ceph-host.image`:

```
ghcr.io/lhns/ceph-nix@sha256:<manifest digest from the release notes>
```

[`release.yml`](.github/workflows/release.yml) runs when `ceph.yml` or `vm-tests.yml` finishes on `main`; the one that
finishes last passes its gate (green ceph and vm-tests runs that cover main's head, which may be a later docs-only
commit) and releases the `image-<track>`
artifacts that `ceph.yml` tested, without rebuilding, if the image differs from the newest `v<ver>-*`
([ADR 0003](docs/adr/0003-releases.md)). The artifacts are kept 7 days: a later release needs `ceph.yml` re-run first.
It compares the image config (the store paths of each layer, env, cmd, labels; without the commit label and the layer
digests, [ADR 0013](docs/adr/0013-release-identity-from-store-paths.md)), not the registry digest.
Publishing is off until the repository variable `PUBLISH` is `true` (Settings, Secrets and variables, Actions,
Variables). Without it the workflow is a dry run: it prints "would publish v20.2.5-1, config digest ..., newest
existing: none" to the run's step summary, and pushes nothing. [`bump.yml`](.github/workflows/bump.yml) opens a
weekly `flake.lock` PR and an issue when upstream publishes a newer Ceph release in the tracked series, or a newer
ceph-csi release than `tests/ceph-csi.json` pins.

## License

The Nix expressions, scripts and docs here are Apache-2.0. Built artifacts contain Ceph (LGPL-2.1/3, parts GPL),
nixpkgs packages under their own licenses; their sources are the pinned upstream sources
in `flake.lock` and the Nix expressions.
