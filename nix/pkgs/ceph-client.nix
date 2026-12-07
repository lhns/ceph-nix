# The Ceph command line tools for a NixOS host, from the same build as the image's Ceph (no second build, same store
# paths; ADR 0004 amendment). nixpkgs' `client` output has ceph, rados, rbd, ceph-conf, mount.ceph and the python it
# needs; osdmaptool, crushtool and monmaptool are in `out` only, so they are copied (not linked) to keep the daemons,
# the mgr and their python out of the closure. Their libraries come from `lib`.
{
  runCommand,
  ceph,
}:
runCommand "ceph-client-${ceph.version}"
  {
    # the whole point: a small closure; `out` would pull in the mgr, the OSD and their python
    disallowedReferences = [ ceph.out ];
    passthru = { inherit (ceph) version; };
    # ceph's outputsToInstall names outputs this package lacks
    meta = removeAttrs ceph.meta [ "outputsToInstall" ] // {
      description = "Ceph command line tools and mount.ceph, from the image's Ceph build";
    };
  }
  ''
    mkdir -p $out/bin
    for f in ${ceph.client}/bin/* ${ceph.client}/bin/.[!.]*; do
      ln -s "$f" $out/bin/
    done
    for t in osdmaptool crushtool monmaptool; do
      cp ${ceph.out}/bin/$t $out/bin/$t
    done
    ln -s bin $out/sbin
    mkdir -p $out/share
    ln -s ${ceph.client}/share/bash-completion $out/share/bash-completion
  ''
