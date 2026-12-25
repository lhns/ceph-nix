# NFS-Ganesha pinned to the release upstream's quay.io/ceph/ceph image ships for this Ceph release (ADR 0008:
# 5.9 for Tentacle 20.2.5, 9.16 for Umbrella 21.2.2), not nixpkgs' 9.13. A different Ganesha major changes the
# rados_cluster recovery behaviour: after `ceph orch upgrade` the export stayed in grace forever (tests/upgrade.sh).
# Same FSALs and options as upstream's RPM: FSAL_CEPH, FSAL_RGW, RADOS_RECOV, RADOS_URLS, the Prometheus exporter
# (USE_MONITORING; 5.9 builds it only with prometheus-cpp, 9.x bundles its own) and, on 9.x, QoS (ENABLE_QOS: the
# QOS_BLOCK of exports and `ceph nfs cluster qos`). Cluster QoS (`Cqos_Port`, which cephadm 21.2 always writes) is not
# in 9.16, nor in upstream's image: it first appears in V16.0.
# Both use the nTIRPC submodule of their release: nixpkgs' ntirpc is a different version.
{
  pkgs,
  ceph,
  version ? "5.9",
}:
let
  inherit (pkgs) lib;
  nixpkgsGanesha = pkgs.nfs-ganesha;
  ganesha9 = lib.versionAtLeast version "9";
  hashes = {
    "5.9" = "sha256-cqX69vc9wPklguqXMnp75zai6vtBrl6IgfwFbNHaKBA=";
    "9.16" = "sha256-OkKQ5z9lsKu2NxW7TuBg2ag4bI6DK5e2ZGVby3zN0W0=";
  };
in
pkgs.stdenv.mkDerivation (finalAttrs: {
  pname = "nfs-ganesha";
  inherit version;

  outputs = [
    "out"
    "man"
    "tools"
  ];

  src = pkgs.fetchFromGitHub {
    owner = "nfs-ganesha";
    repo = "nfs-ganesha";
    tag = "V${finalAttrs.version}";
    fetchSubmodules = true; # the bundled nTIRPC of this release
    hash = hashes.${version};
  };

  patches = [
    # 5.9's CMakeLists has the same dbus block as 9.x (offset only)
    "${pkgs.path}/pkgs/by-name/nf/nfs-ganesha/allow-bypassing-dbus-pkg-config-test.patch"
    # ganesha-rados-grace returned from main with librados running: 0.5-2.4 % of runs aborted or segfaulted in static
    # destruction (cephadm's grace-table add/remove fails with it). Upstream b067d801, in no release up to V10.0.
    (./nfs-ganesha + "/rados-grace-shutdown-${version}.patch") # 5.9: a port
  ];

  preConfigure = "cd src";

  env.NIX_CFLAGS_COMPILE = toString [
    "-Wno-redundant-move"
    "-Wno-error"
    "-std=gnu17"
    "-Wno-incompatible-pointer-types"
    "-Wno-int-conversion"
    "-Wno-implicit-function-declaration"
  ];

  cmakeFlags = [
    "-DCMAKE_POLICY_VERSION_MINIMUM=3.5"
    "-DUSE_SYSTEM_NTIRPC=OFF"
    "-DSYSSTATEDIR=/var"
    "-DENABLE_VFS_POSIX_ACL=ON"
    "-DUSE_ACL_MAPPING=ON"
    "-DCMAKE_BUILD_WITH_INSTALL_RPATH=ON"
    "-DUSE_MONITORING=ON"
    "-DUSE_MAN_PAGE=ON"
    "-DUSE_RADOS_RECOV=ON"
    "-DRADOS_URLS=ON"
    "-DUSE_FSAL_CEPH=ON"
    "-DUSE_FSAL_RGW=ON"
    "-DUSE_DBUS=ON"
    "-DDBUS_NO_PKGCONFIG=ON"
    "-DDBUS_LIBRARY_DIRS=${lib.getLib pkgs.dbus}/lib"
    "-DDBUS_INCLUDE_DIRS=${lib.getDev pkgs.dbus}/include/dbus-1.0\;${lib.getLib pkgs.dbus}/lib/dbus-1.0/include"
    "-DDBUS_LIBRARIES=dbus-1"
  ]
  ++ lib.optionals ganesha9 [ "-DENABLE_QOS=ON" ]
  # 5.9 turns monitoring off, with only a warning, unless this variable is set (the config file of prometheus-cpp does not)
  ++ lib.optionals (!ganesha9) [
    "-Dprometheus-cpp_INCLUDE_DIR=${lib.getDev pkgs.prometheus-cpp}/include"
  ];

  nativeBuildInputs = with pkgs; [
    cmake
    pkg-config
    bison
    flex
    sphinx
    dbus
  ];

  buildInputs =
    with pkgs;
    [
      acl
      krb5
      xfsprogs
      btrfs-progs
      jemalloc
      dbus.lib
      libcap
      liburcu
      nfs-utils
      util-linux.dev
      libnsl
      ceph
    ]
    ++ lib.optional (!ganesha9) pkgs.prometheus-cpp;

  postPatch = ''
    substituteInPlace src/tools/mount.9P --replace-fail "/bin/mount" "/usr/bin/env mount"
    # the default config path must be /etc/ganesha/ganesha.conf (Rook mounts it there), not the store's etc
    sed -i 's|GANESHA_CONFIG_PATH "@SYSCONFDIR@/ganesha/ganesha.conf"|GANESHA_CONFIG_PATH "/etc/ganesha/ganesha.conf"|' src/include/config-h.in.cmake
    grep -q 'GANESHA_CONFIG_PATH "/etc/ganesha/ganesha.conf"' src/include/config-h.in.cmake
  ''
  + lib.optionalString ganesha9 ''
    # The exporter starts only with Enable_Metrics (default false), which cephadm 21.2 never writes although it
    # opens 9587 for it. Default it on; an explicit `Enable_Metrics = false` still wins.
    sed -i 's|CONF_ITEM_BOOL("Enable_Metrics", false,|CONF_ITEM_BOOL("Enable_Metrics", true,|' src/support/nfs_read_conf.c
    grep -q 'CONF_ITEM_BOOL("Enable_Metrics", true,' src/support/nfs_read_conf.c
  ''
  + lib.optionalString (!ganesha9) ''
    # 5.9 sizes the "--cluster=<name>" buffer as strlen+8, but the prefix alone is 10 chars + NUL: a heap overflow
    # on every RGW export load when a cluster name is set (cephadm sets it). Fixed in 9.x (+11); fortify aborts on it.
    substituteInPlace src/FSAL/FSAL_RGW/main.c \
      --replace-fail 'clen = strlen(RGWFSM.cluster) + 8;' 'clen = strlen(RGWFSM.cluster) + 11;'
  '';

  postFixup = ''
    # the bundled nTIRPC and ganesha's own libraries: every binary and module finds them
    for f in $out/bin/* $(find $out/lib -name '*.so*' -type f); do
      patchelf --add-rpath $out/lib "$f" 2>/dev/null || true
    done
  '';

  # a silently disabled feature must fail the build, not a VM test
  doInstallCheck = true;
  installCheckPhase = ''
    nfsd=$(readlink -f "$out/lib/libganesha_nfsd.so")
    for s in Monitoring_Port ${lib.optionalString ganesha9 "Enable_Metrics enable_qos"}; do
      grep -aq "$s" "$nfsd" || { echo "$nfsd lacks the config item $s"; exit 1; }
    done
    ${lib.optionalString ganesha9 "test -e $out/lib/libganesha_monitoring.so"}
  '';

  postInstall = ''
    # broken paths, unused (nixpkgs' fixup also moves lib64 into lib, leaving lib64 as a symlink: the compiled-in
    # FSAL path keeps working)
    rm -rf $out/lib64/pkgconfig
    ${lib.optionalString (lib.versionAtLeast version "9") "rm -rf $out/lib/pkgconfig # 9.x installs it here"}
    install -Dm755 ../tools/mount.9P $tools/bin/mount.9P
    # policy for the D-Bus statistics interface
    install -Dm644 $src/src/scripts/ganeshactl/org.ganesha.nfsd.conf $out/etc/dbus-1/system.d/org.ganesha.nfsd.conf
  '';

  meta = nixpkgsGanesha.meta;
})
