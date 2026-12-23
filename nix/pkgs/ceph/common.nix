# Build deltas against nixpkgs' Ceph scope that both tracks share (ADR 0011, ADR 0002 "Accepted build deviations"):
# the allocator, rocksdb and RBD cache options of upstream's el9/el10 spec. Used as a scope overlay.
{
  lib,
  fuse3,
}:
{
  # Tentacle's rocksdb fork lacks `#include <cstdint>` in db/blob/blob_file_meta.h (Umbrella's has it); the
  # bundled rocksdb is configured with Ceph's CXX flags, so force the include for C++ (joined form: cmakeFlags are split at spaces)
  forceCstdint ? false,
}:
final: prev: {
  # Source patch for both tracks (ADR 0014): device ids of OSDs on stacked devices other than dm. Applied
  # first, before the per-track lists in default.nix; its number is only a name, the lists define the order.
  ceph-src = prev.ceph-src.overrideAttrs (old: {
    patches = old.patches ++ [ ./patches/common/0025-blkdev-stacked-devices.patch ];
  });

  ceph =
    (prev.ceph.override ({
      # nixpkgs links jemalloc when it can; upstream builds with tcmalloc (gperftools), which
      # osd_memory_target autotuning and `ceph tell <osd> heap` rely on
      jemalloc = null;
      # upstream links Ceph's own rocksdb fork (src/rocksdb) statically, not the facebook/rocksdb of nixpkgs
      ceph-rocksdb = null;
      # the bundled rocksdb's CMake wants a static liburing (src/liburing, as upstream's spec builds it)
      liburing = null;
      # ceph-fuse and the OSD's FuseStore build against fuse3 (upstream from Tentacle 20.2.5 on); nixpkgs has fuse 2
      fuse = fuse3;
    })).overrideAttrs
      (old: {
        # later -D wins over nixpkgs' flags
        cmakeFlags =
          old.cmakeFlags
          ++ [
            (lib.cmakeFeature "ALLOCATOR" "tcmalloc")
            (lib.cmakeBool "WITH_SYSTEM_ROCKSDB" false)
            (lib.cmakeBool "WITH_SYSTEM_LIBURING" false)
            # the spec builds the SSD mode of the persistent write-back cache; nixpkgs leaves it off
            (lib.cmakeBool "WITH_RBD_SSD_CACHE" true)
          ]
          ++ lib.optional forceCstdint (lib.cmakeFeature "CMAKE_CXX_FLAGS" "-includecstdint");
      });
}
