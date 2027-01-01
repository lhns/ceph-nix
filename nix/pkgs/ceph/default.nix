# The two Ceph tracks, both nixpkgs' Ceph scope with overrides: `tentacle` (20.2.5) and `umbrella` (21.2.2). Neither is
# a cache.nixos.org hit; CI builds each once per derivation and caches it (ADR 0011).
# Build recipe, dependencies and the s3select/mgr-interpreter patches are nixpkgs'; both patches are still needed on
# 21.2.2 (s3select submodule unchanged since 20.2.4; 21.2.1's #73108 only turns s3select off by default; ceph/ceph#67904
# unmerged).
{
  lib,
  callPackage,
  ceph,
  fetchurl,
  grpc,
  protobuf,
}:
let
  common = callPackage ./common.nix { };
  pmdk = callPackage ../pmdk.nix { };

  # nixpkgs' patches stay; they are applied to this tarball
  cephSource = version: hash: _final: prev: {
    ceph-src = prev.ceph-src.overrideAttrs {
      inherit version;
      src = fetchurl {
        url = "https://download.ceph.com/tarballs/ceph-${version}.tar.gz";
        inherit hash;
      };
    };
  };

  # The folder of a patch file says where it applies (ADR 0015): patches/common/ on both tracks unchanged,
  # patches/tentacle/ and patches/umbrella/ on that track only (an Umbrella variant keeps its Tentacle file's name).

  # Fixes that Tentacle carries until a 20.2.x release has them (ADR 0015): upstream fixes that 20.2.5 lacks
  # (0001-0005; 0018, a port of an open PR; 0019-0020, open PRs; 0021, a commit on main; 0022, an open backport; 0023, a
  # port of a commit on main; 0026, an open backport; 0034, a merged backport; 0037, a port of a commit on main; 0044 and
  # 0052, open Umbrella backports whose code equals the open Tentacle backports, the same files as Umbrella's; 0062 and
  # 0063, the encrypted-OSD fixes: the Tentacle backports #74472 (merged, in no release) and #74292 (merged, in no
  # release)) and patches of our own (0006-0012, 0024, 0057). Added to nixpkgs' ceph-src patches, so they
  # reach the whole build: the OSD, the mgr's cephadm module and the cephadm of image and host (nix/pkgs/cephadm.nix
  # reads it from the ceph output).
  tentacleBackports = [
    ./patches/tentacle/0001-osd-snapmapper-purged-snaps-scrub.patch
    ./patches/tentacle/0002-cephadm-osd-redeploy-ok-to-stop.patch
    ./patches/tentacle/0003-cephadm-crash-dir-owner.patch
    ./patches/tentacle/0004-cephadm-rotate-osd-mds-keys-only-if-insecure.patch
    ./patches/common/0005-mds-rogue-reference-to-purging-inode.patch
    ./patches/tentacle/0006-cephadm-mgmt-gateway-nginx-temp-paths.patch
    ./patches/tentacle/0007-cephadm-mgmt-gateway-open-internal-port.patch
    ./patches/tentacle/0008-cephadm-mgmt-gateway-dashboard-upstream-retry.patch
    ./patches/tentacle/0009-cephadm-osd-key-rotation-stop-timeout.patch
    ./patches/common/0010-mgr-crash-post-nonempty-input.patch
    ./patches/tentacle/0011-cephadm-nfs-fence-removes-rgw-key.patch
    ./patches/tentacle/0012-exporter-skip-only-mgr-daemon-sockets.patch
    ./patches/tentacle/0018-mds-dont-cow-unreferenced-old-inode.patch
    ./patches/common/0019-mds-flush-log-when-file-update-blocks-others.patch
    ./patches/common/0020-osd-scrub-restore-failed-target-before-requeue.patch
    ./patches/common/0021-osd-scrub-send-real-reservation-nonce-in-grant.patch
    ./patches/tentacle/0022-cephadm-mgmt-gateway-dashboard-upstreams-by-ip.patch
    ./patches/tentacle/0023-cephadm-prometheus-sd-mgr-target-by-ip.patch
    ./patches/tentacle/0024-cephadm-monitoring-peers-and-urls-by-ip.patch
    ./patches/tentacle/0026-mon-retry-pings-to-dead-peers.patch
    ./patches/tentacle/0034-bluefs-log-seq-reservation.patch
    ./patches/tentacle/0037-cephadm-reconfig-unit-meta-ports.patch
    ./patches/common/0044-osd-ectransactionl-write-and-truncate-keep-the-stripe.patch
    ./patches/common/0052-mon-log-acks-reach-daemons-on-peons.patch
    ./patches/tentacle/0057-rocksdb-include-cstdint.patch
    ./patches/tentacle/0062-cephadm-osd-key-rotation-helper-run-with-bash.patch
    ./patches/common/0063-ceph-volume-process-call-communicate.patch
  ];

  # The own and upstream fixes that Umbrella (21.2.2) still lacks, per patch as in ADR 0015. 0006, 0007, 0008 and 0011
  # are variants whose test hunks follow 21.x's split of the cephadm tests (tests/services/; 0007 also starts from 21.x's
  # default port 443); 0001 is upstream's Umbrella backport (Tentacle's file is the Tentacle backport, with other context)
  # and 0018 the upstream commit unchanged (Tentacle's is the port). 0009 and 0012 are variants by context only (Tentacle's
  # files need fuzz on 21.2.2). 0022 is the open Umbrella backport #73004 and 0024's
  # variant follows 21.x's code (a second Loki site) and tests; 0019-0021 are the same files as Tentacle's; 0026 is the
  # open Umbrella backport (its test context differs from Tentacle's); 0002-0004 and 0023 are in 21.2.0. 0031 is the open
  # backport #73852 (the coroutine stack that every optimized-EC CALL op ending without a yield leaked); 0037 is only our
  # unit.meta test (the fix is in 21.2.1). 0038 (the open Umbrella backport) gives x86 CPUs without PCLMULQDQ the generic
  # crc32c; 0041 Ganesha's service map name; 0043 (the open Umbrella backport #71277) moves the cache trim throttle counter
  # into MDCache's logger (a trim that reaches mds_cache_trim_threshold aborts the MDS). 0044-0056 are open, approved
  # Umbrella backports of fixes merged on main: legacy-EC write+truncate corruption (0044, Tentacle too), optimized-EC
  # data and crash fixes (0045-0050; 0049 is regenerated on 0031), PGLog (0051), the mons' log acks (0052, Tentacle
  # too), MDS asserts and a flock hang (0053-0055) and a libcephfs readdirplus skip (0056). 0064 is the open Umbrella-only
  # backport #73708 (`ceph cephadm osd activate` skipped the OSDs created from a named OSD spec; Tentacle lacks the
  # filter) with our unit tests. 0062 (cephadm: the key-rotation helper runs with /bin/bash, not from a noexec /tmp;
  # open Umbrella backport #74473) and 0063 (ceph-volume: process.call() always uses communicate(); open Umbrella
  # backport #74291, the same file as Tentacle's) fix encrypted OSDs. 21.2.1 brought 0032-0035, 0040 and the #71980 half of 0031, which are dropped.
  umbrellaBackports = [
    ./patches/umbrella/0001-osd-snapmapper-purged-snaps-scrub.patch
    ./patches/common/0005-mds-rogue-reference-to-purging-inode.patch
    ./patches/umbrella/0006-cephadm-mgmt-gateway-nginx-temp-paths.patch
    ./patches/umbrella/0007-cephadm-mgmt-gateway-open-internal-port.patch
    ./patches/umbrella/0008-cephadm-mgmt-gateway-dashboard-upstream-retry.patch
    ./patches/umbrella/0009-cephadm-osd-key-rotation-stop-timeout.patch
    ./patches/common/0010-mgr-crash-post-nonempty-input.patch
    ./patches/umbrella/0011-cephadm-nfs-fence-removes-rgw-key.patch
    ./patches/umbrella/0012-exporter-skip-only-mgr-daemon-sockets.patch
    ./patches/umbrella/0018-mds-dont-cow-unreferenced-old-inode.patch
    ./patches/common/0019-mds-flush-log-when-file-update-blocks-others.patch
    ./patches/common/0020-osd-scrub-restore-failed-target-before-requeue.patch
    ./patches/common/0021-osd-scrub-send-real-reservation-nonce-in-grant.patch
    ./patches/umbrella/0022-cephadm-mgmt-gateway-dashboard-upstreams-by-ip.patch
    ./patches/umbrella/0024-cephadm-monitoring-peers-and-urls-by-ip.patch
    ./patches/umbrella/0026-mon-retry-pings-to-dead-peers.patch
    ./patches/umbrella/0031-osd-ec-coroutine-lifecycle.patch
    ./patches/umbrella/0037-cephadm-reconfig-unit-meta-ports.patch
    ./patches/umbrella/0038-common-crc32c-generic-code-without-pclmul.patch
    ./patches/umbrella/0041-cephadm-nfs-ganesha-service-map-name-is-the-daemon-name.patch
    ./patches/umbrella/0043-mds-cache-trim-throttle-counter-in-the-mds-cache-logger.patch
    ./patches/common/0044-osd-ectransactionl-write-and-truncate-keep-the-stripe.patch
    ./patches/umbrella/0045-osd-ec-optimized-truncate-and-write-in-one-page-rollback.patch
    ./patches/umbrella/0046-osd-ec-extent-cache-replayed-reads-wait-for-the-invalidating-write.patch
    ./patches/umbrella/0047-osd-ec-optimized-zero-and-truncate-in-one-op.patch
    ./patches/umbrella/0048-osd-ec-call-coroutine-keeps-pg-log-versions.patch
    ./patches/umbrella/0049-osd-ec-coroutine-waiting-ops-keep-their-order.patch
    ./patches/umbrella/0050-osd-ec-peering-stale-pwlc-after-rollback.patch
    ./patches/umbrella/0051-osd-pglog-reset-complete-to-on-an-empty-log.patch
    ./patches/common/0052-mon-log-acks-reach-daemons-on-peons.patch
    ./patches/umbrella/0053-mds-clear-batch-op-map.patch
    ./patches/umbrella/0054-mds-cdir-mark-dirty-out-of-order-commits.patch
    ./patches/umbrella/0055-mds-flock-upgrade-drops-the-shared-lock-entry.patch
    ./patches/umbrella/0056-client-readdirplus-at-a-dirfrag-hash-boundary.patch
    ./patches/umbrella/0062-cephadm-osd-key-rotation-helper-run-with-bash.patch
    ./patches/common/0063-ceph-volume-process-call-communicate.patch
    ./patches/umbrella/0064-cephadm-osd-activate-named-spec-affinity.patch
  ];

  # Own patches of both tracks (ADR 0017): the mgr's device list gets the by-path link, and `ceph device light` reports a
  # failed blink. The same patch files apply to 20.2.5 and 21.2.2; the Python tests are part of them. (The patch that
  # reports the physical disks under stacked devices lives in common.nix, ADR 0014.)
  deviceLightPatches = [
    ./patches/common/0013-mgr-device-path-by-devname.patch
    ./patches/common/0014-mgr-device-light-errors.patch
  ];

  # Own cephadm fixes of both tracks (ADR 0015, 0015-0017, 0039): no key in cephadm.log, `upgrade start --limit` applies
  # within a batch, mgr/mon keys rotated only while insecure, the upgrade CPU check takes the level the image declares.
  # 0015 and 0016 are the same files on both tracks; 0017 and 0039 have an Umbrella variant (21.2.1's #73464 changed the
  # same upgrade.py code), so the list takes the track's folder. The tests are part of them.
  cephadmUpgradeFixes = track: [
    ./patches/common/0015-cephadm-redact-keys-in-deploy-log.patch
    ./patches/common/0016-cephadm-upgrade-limit-within-batch.patch
    (./patches + "/${track}/0017-cephadm-rotate-mgr-mon-keys-only-if-insecure.patch")
    (./patches + "/${track}/0039-cephadm-upgrade-cpu-check-reads-image-label.patch")
  ];

  # Own mgr fix of both tracks (ADR 0015, 0030): the prometheus module restarts its HTTP engine only when one of its own
  # settings changed, not on every config notification. The same file applies to 20.2.5 and 21.2.2; the test is part of it.
  mgrPrometheusFixes = [
    ./patches/common/0030-mgr-prometheus-restart-engine-only-on-own-settings.patch
  ];

  # Own mon fix of both tracks (ADR 0015, 0059): a peon that re-sends its routed requests after an election names their
  # entity, as the first forward does (without it, unmanaged-snap pool ops of `profile rbd` clients got EPERM). The same
  # file applies to 20.2.5 and 21.2.2; the test is the VM test mon-routed-eperm.
  monResendFixes = [
    ./patches/common/0059-mon-resent-routed-requests-keep-the-entity-name.patch
  ];

  # Own cephadm smb fix of both tracks (ADR 0015, 0058): a clustered, non-domain smbd imports the users into the CTDB
  # passdb at every start, as the non-clustered one already does; configwatch alone missed changes it read while not
  # leader. 0060 (mgr smb) rejects users sambacc's import fails on (no password or nt_hash), which with 0058 would keep
  # smbd from starting. The same files apply to 20.2.5 and 21.2.2; the tests are part of them.
  smbPassdbFixes = [
    ./patches/common/0058-cephadm-smb-clustered-passdb-import-at-start.patch
    ./patches/common/0060-mgr-smb-reject-users-without-a-password.patch
  ];

  # Own messenger fix of both tracks (ADR 0015, 0061): rebind() marks the old connections down only once the new address
  # is set, so a peer never resends unacked messages into a session opened with the old address (messages delivered
  # twice to an OSD just marked down). The same file applies to 20.2.5 and 21.2.2; the test is the VM test
  # ec-markdown-dup.
  msgrRebindFixes = [
    ./patches/common/0061-msg-rebind-drops-sessions-after-the-new-address.patch
  ];

  # The PG-merge race fix of both tracks (ADR 0020), applied after the other lists: 0027 the upstream nopgchange skip in
  # adjust_pgs (5c6e53d3bf, in no release), 0028 (mgr) merges only on stats of the current mapping, 0029 (OSD) backs off a
  # premerge that would wait for backfill. One fix, carried and dropped together; the same files apply to 20.2.5 and
  # 21.2.2.
  mergeRaceFixes = [
    ./patches/common/0027-mgr-skip-nopgchange-pools-in-adjust-pgs.patch
    ./patches/common/0028-mgr-merge-only-on-stats-of-the-current-mapping.patch
    ./patches/common/0029-osd-back-off-premerge-that-waits-for-backfill.patch
  ];

  # Own OSD fix of both tracks (ADR 0015, 0036), applied after the other lists but 0065: split children of a PG created
  # during a map change are primed (the _finish_splits pg_slots abort). The same file applies to both. The test hook that pg-split-race needs is
  # not in it: it is `splitHookPatch`, applied only to the `*-split-hook` variants below (ADR 0022).
  splitRaceFixes = [
    ./patches/common/0036-osd-prime-split-children-of-pgs-created-during-a-map-change.patch
  ];

  # Own cephadm feature of both tracks (ADR 0015, 0065), applied after the other lists: an OSD lives wherever its LVs are
  # found. A host whose inventory shows the LVs of an OSD that is down and last ran elsewhere gets its daemon without an
  # explicit `ceph cephadm osd activate` (module option osd_adopt_on_arrival, default on); an OSD whose db/wal LV is
  # missing is never deployed (health warning CEPHADM_OSD_INCOMPLETE); the old host's stale daemon record is removed
  # (stopped ones too, and those on offline hosts are forgotten). The code differs per track (Tentacle has no
  # post_create_cfg), so the list takes the track's folder; the tests are part of each file.
  osdAdoptOnArrival = track: [
    (./patches + "/${track}/0065-cephadm-osd-adopt-on-arrival.patch")
  ];

  # Test hook of pg-split-race (osd_debug_shard_map_advance_delay), applied after everything else, and only to the
  # `tentacle-split-hook` and `umbrella-split-hook` variants: test-only options never reach a production build (ADR 0022).
  splitHookPatch = ../../tests/pg-split-race/shard-map-advance-delay.patch;

  # Own dashboard fix of both tracks (ADR 0015, 0042): the area charts' time axis ends at the data. The tarball ships the
  # dashboard prebuilt (ADR 0002), so besides the source patch (with its jest spec) the same edit goes into every locale's
  # minified bundle: `timeScale: { addSpaceOnEdges: 0 }` in AreaChartComponent's chart options. The patched anchor is one
  # place per locale; the build fails if a locale lacks it (a release that renames the minified code needs a new anchor).
  dashboardChartFixes = [
    ./patches/common/0042-dashboard-area-chart-time-axis-ends-at-the-data.patch
  ];
  dashboardChartBundle = ''
    bundles=src/pybind/mgr/dashboard/frontend/dist/browser
    anchor='{legend:{enabled:this.legendEnabled},axes:{bottom:{mapsTo:"date"'
    files=$(grep -rlF --include='*.js' "$anchor" $bundles)
    [ "$(echo "$files" | wc -l)" -eq "$(ls -d $bundles/*/ | wc -l)" ] \
      || { echo "dashboard bundle: expected one area chart per locale, found: $files" >&2; exit 1; }
    for f in $files; do
      substituteInPlace "$f" --replace-fail "$anchor" '{timeScale:{addSpaceOnEdges:0},legend:{enabled:this.legendEnabled},axes:{bottom:{mapsTo:"date"'
    done
  '';

  # The patches of a track on top of nixpkgs' (and common.nix's): its backports, then the lists both tracks share, then
  # `extraPatches` (none in the production builds).
  trackSource = track: backports: extraPatches: _final: prev: {
    ceph-src = prev.ceph-src.overrideAttrs (old: {
      patches =
        old.patches
        ++ backports
        ++ deviceLightPatches
        ++ cephadmUpgradeFixes track
        ++ mgrPrometheusFixes
        ++ monResendFixes
        ++ dashboardChartFixes
        ++ smbPassdbFixes
        ++ msgrRebindFixes
        ++ mergeRaceFixes
        ++ splitRaceFixes
        ++ osdAdoptOnArrival track
        ++ extraPatches;
      postPatch = (old.postPatch or "") + dashboardChartBundle;
    });
  };

  # librbd's persistent write-log cache on persistent memory, with the shared libpmem/libpmemobj (upstream el9);
  # Tentacle only
  tentacleRbdRwl = _final: prev: {
    ceph = prev.ceph.overrideAttrs (old: {
      buildInputs = old.buildInputs ++ [ pmdk ];
      cmakeFlags = old.cmakeFlags ++ [
        (lib.cmakeBool "WITH_RBD_RWL" true)
        (lib.cmakeBool "WITH_SYSTEM_PMDK" true)
      ];
    });
  };

  umbrellaScope = final: prev: {
    # 21.x installs the Cython bindings with `python -m pip install --no-build-isolation --no-deps`
    # (offline); 20.x used setup.py. The env is a callPackage of python-env.nix, so extend its withPackages.
    ceph-python-env = prev.ceph-python-env.override {
      ceph-python = final.ceph-python // {
        withPackages = f: final.ceph-python.withPackages (ps: f ps ++ [ ps.pip ]);
      };
    };

    # 21.x's ceph.deployment.tls_utils (used by the service specs) imports cryptography.
    ceph-python-common = prev.ceph-python-common.overridePythonAttrs (old: {
      dependencies = old.dependencies ++ [ final.ceph-python.pkgs.cryptography ];
    });
  };

  # Each track as a function of its extra source patches: `[ ]` is the production build; the `*-split-hook` variants
  # below differ only in splitHookPatch.
  mkTentacle =
    extraPatches:
    (ceph.overrideScope (
      lib.composeManyExtensions [
        common
        tentacleRbdRwl
        (cephSource "20.2.5" "sha256-kWFh03HS9BpWfqeMAnnvJRUCF3mgbqIjwZAKABBS94M=") # nixpkgs is at 20.2.4
        (trackSource "tentacle" tentacleBackports extraPatches)
      ]
    )).ceph;

  mkUmbrella =
    extraPatches:
    (ceph.overrideScope (
      lib.composeManyExtensions [
        common
        (cephSource "21.2.2" "sha256-1U63AKMMreXm337qShrRrKUPP9rEg160442+IWsOYoc=")
        (trackSource "umbrella" umbrellaBackports extraPatches)
        umbrellaScope
      ]
    )).ceph.overrideAttrs
      (old: {
        # 21.x builds the NVMe-oF gateway monitor client unconditionally (20.x only on some distros);
        # it runs protoc and grpc_cpp_plugin from these packages' CMake targets.
        buildInputs = old.buildInputs ++ [
          grpc
          protobuf
        ];

        # CMake's FindProtobuf module defines some protobuf:: targets, then gRPC's config loads protobuf's
        # own config and fails on the half-defined export set; use protobuf's config throughout, as the
        # comment above this call in src/CMakeLists.txt intends.
        # systemd/CMakeLists.txt prefers systemd's pkg-config unit dir (a read-only store path, now that
        # systemd.pc is on the pkg-config path) over nixpkgs' -DSYSTEMD_SYSTEM_UNIT_DIR=$out/...; honour the -D.
        postPatch = (old.postPatch or "") + ''
          substituteInPlace src/CMakeLists.txt \
            --replace-fail "find_package(Protobuf REQUIRED)" "find_package(Protobuf CONFIG REQUIRED)"
          substituteInPlace systemd/CMakeLists.txt \
            --replace-fail 'pkg_get_variable(SYSTEMD_SYSTEM_UNIT_DIR "systemd" "systemd_system_unit_dir")' \
                           'set(SYSTEMD_SYSTEM_UNIT_DIR "''${SYSTEMD_SYSTEM_UNIT_DIR}")'
        '';

        cmakeFlags = old.cmakeFlags ++ [
          # 21.x clones Catch2 (unit tests only) with CPM at configure time; no network in the sandbox.
          (lib.cmakeBool "WITH_CATCH2" false)
          # Never download at configure time: a dependency that would be fetched is skipped and then
          # shows up as a configure or compile error instead of a network error.
          (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
        ];
      });
in
{
  tentacle = mkTentacle [ ];
  umbrella = mkUmbrella [ ];
  # The same builds plus the test hook, for the pg-split-race VM test only: never released (ADR 0022)
  tentacle-split-hook = mkTentacle [ splitHookPatch ];
  umbrella-split-hook = mkUmbrella [ splitHookPatch ];
}
