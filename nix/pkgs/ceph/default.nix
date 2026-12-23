# The two Ceph tracks, both nixpkgs' Ceph scope with overrides: `tentacle` (20.2.5) and `umbrella` (21.2.0). Neither is
# a cache.nixos.org hit; CI builds each once per derivation and caches it (ADR 0011).
# Build recipe, dependencies and the s3select/mgr-interpreter patches are nixpkgs'; both patches are still needed on
# 21.2.0 (s3select submodule unchanged since 20.2.4, ceph/ceph#67904 unmerged).
{
  lib,
  callPackage,
  ceph,
  fetchurl,
  grpc,
  protobuf,
}:
let
  common = callPackage ./common.nix {
    pmdk = callPackage ../pmdk.nix { };
  };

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
  # port of a commit on main; 0026, an open backport; 0034, a merged backport; 0037, a port of a commit on main) and patches of our own (0006-0012, 0024). Added to nixpkgs' ceph-src patches, so they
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
    ./patches/common/0009-cephadm-osd-key-rotation-stop-timeout.patch
    ./patches/common/0010-mgr-crash-post-nonempty-input.patch
    ./patches/tentacle/0011-cephadm-nfs-fence-removes-rgw-key.patch
    ./patches/common/0012-exporter-skip-only-mgr-daemon-sockets.patch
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
  ];

  # The own and upstream fixes that Umbrella (21.2.0) still lacks, per patch as in ADR 0015. 0006, 0007, 0008 and 0011
  # are variants whose test hunks follow 21.2.0's split of the cephadm tests (tests/services/; 0007 also starts from
  # 21.2.0's default port 443); 0001 is upstream's Umbrella backport (Tentacle's file is the Tentacle backport, with
  # other context) and 0018 the upstream commit unchanged (Tentacle's is the port). 0022 is the open Umbrella backport
  # (ported: the test import differs in 21.2.0) and 0024's variant follows 21.2.0's code (a second Loki site) and tests;
  # 0019-0021 are the same files as Tentacle's (same code in 21.2.0); 0026 is the open Umbrella backport (its test
  # context differs from Tentacle's); 0002-0004 and 0023 are in 21.2.0. 0031-0034 are fixes from upstream's umbrella
  # branch after 21.2.0 (0031 also carries the open backport #73852): the optimized-EC coroutine lifecycle (use-after-free on an
  # interval change, and the 128 KiB stack that every op ending without a yield leaked), the Objecter split-op deadlock, ok-to-stop's
  # acting-set check (these three Umbrella only) and the BlueFS log seq race (Tentacle has its own backport's file). 0035
  # (Umbrella only, upstream's umbrella branch after 21.2.0) stores mgmt-gateway's TLS deps with the spec, which ends
  # 21.2.0's reconfigure loop of mgmt-gateway and oauth2-proxy; 20.2.5 has no TLS deps. 0037 is upstream's Umbrella backport
  # of the unit.meta ports fix (merged on `umbrella` after 21.2.0; Tentacle's file is the port of the main commit).
  # 0038 (Umbrella only, the open Umbrella backport) gives x86 CPUs without PCLMULQDQ the generic crc32c: 21.2.0's SSE
  # 4.2 path there reads past short buffers and every daemon and client segfaults; 20.2.5 still has the old code.
  # 0040 (Umbrella only, merged on `umbrella` after 21.2.0) frees the Python objects that 21.2.0's mgr map cache leaks on
  # every invalidation, which grew the active mgr by 100+ MB/min under the prometheus module; 20.2.5's cache is the old one.
  # 0043 (Umbrella only, the open Umbrella backport #71277) moves the cache trim throttle counter into MDCache's logger: in
  # 21.2.0 a trim that reaches mds_cache_trim_threshold aborts the MDS; 20.2.5 has no such counter.
  umbrellaBackports = [
    ./patches/umbrella/0001-osd-snapmapper-purged-snaps-scrub.patch
    ./patches/common/0005-mds-rogue-reference-to-purging-inode.patch
    ./patches/umbrella/0006-cephadm-mgmt-gateway-nginx-temp-paths.patch
    ./patches/umbrella/0007-cephadm-mgmt-gateway-open-internal-port.patch
    ./patches/umbrella/0008-cephadm-mgmt-gateway-dashboard-upstream-retry.patch
    ./patches/common/0009-cephadm-osd-key-rotation-stop-timeout.patch
    ./patches/common/0010-mgr-crash-post-nonempty-input.patch
    ./patches/umbrella/0011-cephadm-nfs-fence-removes-rgw-key.patch
    ./patches/common/0012-exporter-skip-only-mgr-daemon-sockets.patch
    ./patches/umbrella/0018-mds-dont-cow-unreferenced-old-inode.patch
    ./patches/common/0019-mds-flush-log-when-file-update-blocks-others.patch
    ./patches/common/0020-osd-scrub-restore-failed-target-before-requeue.patch
    ./patches/common/0021-osd-scrub-send-real-reservation-nonce-in-grant.patch
    ./patches/umbrella/0022-cephadm-mgmt-gateway-dashboard-upstreams-by-ip.patch
    ./patches/umbrella/0024-cephadm-monitoring-peers-and-urls-by-ip.patch
    ./patches/umbrella/0026-mon-retry-pings-to-dead-peers.patch
    ./patches/umbrella/0031-osd-ec-coroutine-lifecycle.patch
    ./patches/umbrella/0032-osdc-objecter-unlock-before-split-op-callback.patch
    ./patches/umbrella/0033-mgr-ok-to-stop-counts-every-acting-osd.patch
    ./patches/umbrella/0034-bluefs-log-seq-reservation.patch
    ./patches/umbrella/0035-cephadm-mgmt-gateway-persist-tls-deps.patch
    ./patches/umbrella/0037-cephadm-reconfig-unit-meta-ports.patch
    ./patches/umbrella/0038-common-crc32c-generic-code-without-pclmul.patch
    ./patches/umbrella/0040-mgr-free-erased-mgrmapcache-python-objects.patch
    ./patches/umbrella/0041-cephadm-nfs-ganesha-service-map-name-is-the-daemon-name.patch
    ./patches/umbrella/0043-mds-cache-trim-throttle-counter-in-the-mds-cache-logger.patch
  ];

  # Own patches of both tracks (ADR 0017): the mgr's device list gets the by-path link, and `ceph device light` reports a
  # failed blink. The same patch files apply to 20.2.5 and 21.2.0; the Python tests are part of them. (The patch that
  # reports the physical disks under stacked devices lives in common.nix, ADR 0014.)
  deviceLightPatches = [
    ./patches/common/0013-mgr-device-path-by-devname.patch
    ./patches/common/0014-mgr-device-light-errors.patch
  ];

  # Own cephadm fixes of both tracks (ADR 0015, 0015-0017, 0039): no key in cephadm.log, `upgrade start --limit` applies
  # within a batch, mgr/mon keys rotated only while insecure, the upgrade CPU check takes the level the image declares.
  # The same files apply to 20.2.5 and 21.2.0; the tests are part of them.
  cephadmUpgradeFixes = [
    ./patches/common/0015-cephadm-redact-keys-in-deploy-log.patch
    ./patches/common/0016-cephadm-upgrade-limit-within-batch.patch
    ./patches/common/0017-cephadm-rotate-mgr-mon-keys-only-if-insecure.patch
    ./patches/common/0039-cephadm-upgrade-cpu-check-reads-image-label.patch
  ];

  # Own mgr fix of both tracks (ADR 0015, 0030): the prometheus module restarts its HTTP engine only when one of its own
  # settings changed, not on every config notification. The same file applies to 20.2.5 and 21.2.0; the test is part of it.
  mgrPrometheusFixes = [
    ./patches/common/0030-mgr-prometheus-restart-engine-only-on-own-settings.patch
  ];

  # The PG-merge race fix of both tracks (ADR 0020), applied after the other lists: 0027 the upstream nopgchange skip in
  # adjust_pgs (5c6e53d3bf, in no release), 0028 (mgr) merges only on stats of the current mapping, 0029 (OSD) backs off a
  # premerge that would wait for backfill. One fix, carried and dropped together; the same files apply to 20.2.5 and
  # 21.2.0.
  mergeRaceFixes = [
    ./patches/common/0027-mgr-skip-nopgchange-pools-in-adjust-pgs.patch
    ./patches/common/0028-mgr-merge-only-on-stats-of-the-current-mapping.patch
    ./patches/common/0029-osd-back-off-premerge-that-waits-for-backfill.patch
  ];

  # Own OSD fix of both tracks (ADR 0015, 0036), applied last: split children of a PG created during a map change are
  # primed (the _finish_splits pg_slots abort), with the test hook of pg-split-race. The same file applies to both.
  splitRaceFixes = [
    ./patches/common/0036-osd-prime-split-children-of-pgs-created-during-a-map-change.patch
  ];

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
in
{
  tentacle =
    (ceph.overrideScope (
      lib.composeManyExtensions [
        (common {
          withFuse3 = true;
          withRbdRwl = true;
          forceCstdint = true;
        })
        (cephSource "20.2.5" "sha256-kWFh03HS9BpWfqeMAnnvJRUCF3mgbqIjwZAKABBS94M=") # nixpkgs is at 20.2.4
        (_final: prev: {
          ceph-src = prev.ceph-src.overrideAttrs (old: {
            patches =
              old.patches
              ++ tentacleBackports
              ++ deviceLightPatches
              ++ cephadmUpgradeFixes
              ++ mgrPrometheusFixes
              ++ dashboardChartFixes
              ++ mergeRaceFixes
              ++ splitRaceFixes;
            postPatch = (old.postPatch or "") + dashboardChartBundle;
          });
        })
      ]
    )).ceph;

  umbrella =
    (ceph.overrideScope (
      lib.composeManyExtensions [
        (common { withFuse3 = true; })
        (cephSource "21.2.0" "sha256-gtPAJgkWG94TDHxBwzxfiztZGFzep355KbveLLxm44U=")
        (_final: prev: {
          ceph-src = prev.ceph-src.overrideAttrs (old: {
            patches =
              old.patches
              ++ umbrellaBackports
              ++ deviceLightPatches
              ++ cephadmUpgradeFixes
              ++ mgrPrometheusFixes
              ++ dashboardChartFixes
              ++ mergeRaceFixes
              ++ splitRaceFixes;
            postPatch = (old.postPatch or "") + dashboardChartBundle;
          });
        })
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
}
