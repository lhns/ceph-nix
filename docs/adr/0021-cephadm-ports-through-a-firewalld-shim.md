# 21. cephadm opens its ports through a firewalld shim on the NixOS firewall

Status: Accepted (2026-12-21). Replaces the fixed firewall port list of ADR 0004 (`openFirewall`). The design ran on
production hosts as a site's own module before it moved here.

## Context

cephadm opens a daemon's ports only through firewalld. A NixOS host runs the NixOS firewall (nftables backend, table
`inet nixos-fw`) without firewalld, so cephadm finds none and opens nothing. Until now `services.ceph-host.openFirewall`
opened a fixed list to all sources: 3300, 6789, 6800-7300, 8443, 8765, 9283, 9926. Every other port a daemon announces
(the monitoring stack, NFS's extra ports, mgmt-gateway, custom containers) needed a hand-written rule in the site's
config, and failed silently until someone wrote it. A fixed list in this module can never be complete, and opening it
to all sources is wider than a cluster needs.

What cephadm does. The source is `cephadmlib/firewalld.py` and `cephadm.py` of 20.2.5 and 21.2.0 with this repo's
patches. `firewalld.py` is the same on both tracks and in main (ignoring line endings), and no patch here changes it.
- **Detection:** `firewall-cmd` on `PATH`, `systemctl is-enabled firewalld.service` rc 0, and
  `systemctl is-active` printing exactly `active`. There is no D-Bus. If any check fails, cephadm logs at debug level
  and skips the firewall. Detection runs again for every call.
- **Calls, all with `--permanent` except `--reload`:**
  - `--query-port N/tcp`, then `--add-port N/tcp` if the query exits non-zero, for the daemon's announced ports;
    on deploy, redeploy and reconfig.
  - `--query-service S`, then `--add-service S`, with S = `ceph-mon` (mon), `ceph` (mgr, mds, osd) or `nfs` (nfs).
  - `--remove-port N/tcp` after a successful `--query-port`, on `rm-daemon`.
  - `--reload` after each group of calls.
- **Exit codes:** a non-zero `--add-*` raises, and so does `--reload` (`call_throws`). That fails the deploy after
  the daemon has already started. `rm-daemon` catches its errors and keeps the ports open. The query exit code
  means yes (0) or no (anything else).
- **Records:** the announced ports are also written to `/var/lib/ceph/<fsid>/<daemon>/unit.meta` `.ports`, before
  the firewall calls. `rm-daemon` deletes the daemon directory (or moves it to `removed/`) before it closes the
  ports. On 20.2.5 and 21.2.0 a reconfig opens new ports but does not rewrite unit.meta; patch 0037 (ADR 0015)
  carries the upstream fix (ceph/ceph#69043, Umbrella backport #71866).
- **Announced ports:** mon, osd, mds and crash announce `[]`. Umbrella's nfs announces 2049, 9587 and 31311;
  Tentacle's announces only the spec port (2049). A custom container's list can repeat its port, because the mgr
  extends `daemon_spec.ports` in place on every redeploy (upstream bug).

Why not real firewalld:
- **It replaces the NixOS firewall.** On nixpkgs 26.05, `services.firewalld.enable` switches
  `networking.firewall.backend` to `firewalld`. `nixos-fw` is gone, and the allowed ports move into a firewalld zone.
  `extraInputRules` exists only in the nftables backend, so every source-restricted rule would have to be rewritten
  as rich rules. Keeping the nftables backend next to firewalld instead means two input hooks: `nixos-fw` (policy
  drop) and firewalld's `filter_INPUT` (ending in a reject). Every port would then have to pass both.
- **`--permanent` is mutable state outside Nix.** It writes the zone XML under `/etc/firewalld/zones/`. That file
  is either a Nix-managed zone, which the next activation rewrites, or untracked state that a reinstall of the host
  loses.
- **`--add-port` has no source restriction.** cephadm passes no zone, source or rich rule, so the port opens in the
  default zone to every source.

## Decision

`services.ceph-host` includes the shim (`nix/modules/cephadm-firewall.nix`, script `cephadm-firewall.py`) whenever the
NixOS firewall is on, and `openFirewall` is removed (`mkRemovedOptionModule`, so a config that sets it fails with a
message that says what to declare instead). The firewall must use the nftables backend (an assertion). Three pieces:

1. **One named set and one rule in `nixos-fw`.**
   - The set is `set cephadm-ports { type inet_service; include "/run/cephadm-firewall/*.nft" }`, added to the
     table content before the chains.
   - The rule is `ip saddr <clusterSource> tcp dport @cephadm-ports accept`, in `extraInputRules`.
   - `services.ceph-host.firewall.clusterSource` (an IPv4 prefix) has no default: it cannot be derived, because an
     interface prefix can be wider than the cluster, and a guess would open ports to a network the site did not
     choose.
   - Wider exposure stays the site's declared policy in `networking.firewall`: the mon ports, 6800-7300, NFS 2049,
     SMB 445, anything clients outside the cluster source reach. The set only adds the cluster source on top.
2. **A `firewall-cmd` shim** in the system path. It implements exactly cephadm's calls and edits the live set.
   - `--permanent --query-port N/tcp`: prints yes and exits 0 if N is in the set, otherwise no and exit 1.
   - `--permanent --add-port N/tcp`: adds N.
   - `--permanent --remove-port N/tcp`: removes N, unless a unit.meta still records it. Then it keeps N and logs.
   - `--permanent --query-service ceph-mon|ceph|nfs`: exits 0 if all of the service's firewalld ports (3300+6789;
     6800-7300; 2049) are in the host's declared open ports (`allowedTCPPorts`, `allowedTCPPortRanges`), fixed at
     build time. Otherwise it exits 1.
   - `--permanent --add-service S`: for a service whose ports the host does not declare, logs a warning to the
     journal and stderr (for example "nfs: ports 2049/tcp are not declared; declare them in
     networking.firewall.allowedTCPPorts"), prints `success` and exits 0. The set is not changed and the port stays
     closed. Service ports are Nix policy. It does not fail the deploy because cephadm raises only after the daemon
     has started: that left a stray daemon and a failed placement (CEPHADM_DAEMON_PLACE_FAIL on the retry, "port
     already in use") in a test.
   - `--reload`: exits 0 (changes are already live).
   - Anything else (other services, udp, a zone, a call without `--permanent`): logs to stderr and the journal and
     exits 2.

   Every change runs under a lock (`/run/cephadm-firewall/lock`):
   - write the set's elements to `/run/cephadm-firewall/ports.nft`: write a temporary file, then rename it. The
     file holds `elements = { ... }`, or nothing when the set is empty (`elements = { }` is a syntax error);
   - load the set in one `nft -f` transaction (`flush set` plus `add element`).
3. **A `firewalld.service` unit**, which cephadm's probe needs: wanted by multi-user, `After=nftables.service`,
   `PartOf=nftables.service`, `Before=ceph.target`; also `WantedBy=nftables.service`, so a stop and start of
   nftables brings it back (`PartOf` alone only stops it). `/run/cephadm-firewall` comes from tmpfiles, not
   `RuntimeDirectory`, so a stop of the unit does not delete the ports file that the next firewall reload reads.
   - It is a oneshot with RemainAfterExit, and `restartIfChanged = false`. A restart during a switch would leave a
     moment where `is-active` is not `active`, and a deploy in that moment would skip its ports silently.
   - Its job is the refill. ExecStart, and ExecReload for repair, set the set to the union of `.ports` of
     `/var/lib/ceph/*/*/unit.meta`, deduplicated. Daemons in `removed/` are one level deeper, so they are not
     counted.
   - A unit.meta that cannot be parsed is skipped with a warning. The ports already in the set stay, so no port
     closes. A `--remove-port` keeps its port too while one is unreadable, since that file may list it.
   - An assertion rejects `services.firewalld.enable`.

The refill happens inside the ruleset load, not after it. A NixOS firewall reload (nftables.service `ExecReload`,
triggered by any switch that changes the ruleset) deletes and recreates `nixos-fw` in one `nft -f` transaction
(`/var/lib/nftables/deletions.nft`; `flushRuleset` is off). So the set comes back empty, as NixOS's own `temp-ports`
set does. Refilling afterwards would leave a window with the ports closed. The `include` inside the set puts the
elements into the same transaction, so there is no window.

So the unit does not refill after each load. It fills the set at boot and on its first start, when `/run` is empty
and there is nothing to break. Checked with nft 1.1.6 (`nft --check`):
- an include inside a set block parses;
- a glob with no matching file is accepted, even when the directory does not exist (boot, and the build-time
  `checkRuleset` sandbox);
- an empty file is accepted.

The records are the only durable state. The `/run` file is a copy of the live set for the next reload, and the next
boot rebuilds it from unit.meta. Moving `/var/lib/ceph` to a new host carries the ports.

Without the NixOS firewall (`networking.firewall.enable = false`) every port is open; the module adds no shim, and
cephadm finds no firewalld and skips the firewall.

## Consequences

- **A breaking change for configs of the module:** `openFirewall` is gone, `clusterSource` must be set, and the
  firewall must use nftables. Ports that `openFirewall` opened to all sources (8443, 8765, 9283, 9926) are now opened
  by cephadm to the cluster source only; a site that serves them further declares them itself. The mon ports and
  6800-7300 must be declared by the site: the shim never opens a firewalld service's ports, it only reports whether
  the host declares them.
- **Existing daemons are covered at the first start, without a redeploy,** because the refill reads their unit.meta.
- **Every deploy on every host calls the shim.** A shim bug fails deploys and could stall a round. The failure surface
  is a few calls whose argv and exit codes are fixed by the code above, and they are tested per track.
- **A port opened by a reconfig alone** (a spec port change without a redeploy) is live until the next reboot or
  refill if the release does not record it (20.2.5 and 21.2.0 without patch 0037). The same holds for a port that is
  not recorded at all (iSCSI's 3260, the bootstrap dashboard port). A redeploy records it.
- **A firewall reload briefly drops new connections on every port, the set's and the open ones alike.** The VM test
  measured it: during `systemctl reload nftables` a new SYN is now and then lost and retransmitted after 1 s (about
  one per reload per worker at 300 connects/s). The cause is not established; a likely one is that the new `input`
  chain (policy drop) is hooked before its rules are committed. It is not the set's doing, so the test compares the
  set's port with port 8080 connected to at the same moment, and only a gap of the set alone fails it.
- **If nftables.service is stopped,** firewalld.service stops with it (`PartOf`), and cephadm skips the firewall.
- **NFS on a host without 2049 declared deploys, its port stays closed, and the journal warns** (tag
  `cephadm-firewall`). A failed deploy would be worse: see the `--add-service` bullet.

## Verification

- **Unit tests** (`checks.cephadm-firewall-shim`): the argv parser, the ports file, the nft transactions, the refill
  and its handling of unreadable unit.meta files, with nft faked.
- **VM test per track** (`checks.cephadm-firewall-tentacle`, `-umbrella`). It drives the track's real `cephadmlib`
  (`Firewalld`, `update_firewalld`) against the shim on the real firewall. The code comes from this repo's patched Ceph
  source (nixpkgs' `ceph-src`, an `applyPatches` of the tarball): a download and a patch, no Ceph build. It checks:
  - the probe logs `firewalld ready`;
  - a port opens for an allowed source and stays closed for another source (port 9047);
  - the port survives `systemctl reload nftables`: the set is unchanged, and a connect loop on the set's port during
    the reloads is no slower than one on an open port (see Consequences);
  - the set is refilled from unit.meta after a reboot;
  - the port closes when its daemon directory is removed and `close_ports` runs;
  - the three services: yes where declared, a warning in the journal and an unchanged set where not;
  - unknown calls exit non-zero;
  - recorded lists as test vectors: `[9928, 9928, ...]`, `[443, 29443]`, `[2049, 9587, 31311]`.
- **The ceph-host VM test** runs a two-node cluster with the shim: cephadm's log shows `firewalld ready` on both
  hosts, every port the daemons record is in the set, and after the reboot the set equals the recorded ports. This
  also covers what the VM test above cannot: that the mgr's SSH session finds `firewall-cmd` on `PATH`.
