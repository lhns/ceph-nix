# Python unit tests of cephadm (src/cephadm/tests), of ceph-volume's process and encryption code (patch 0063's tests) and of the mgr cephadm, orchestrator and smb modules (src/pybind/mgr/{cephadm,orchestrator,smb}/tests,
# plus the tests of patches 0010 and 0030 in src/pybind/mgr/tests), run on
# the patched Ceph source of a track (`ceph.src`, an applyPatches over the release tarball). Needs no compiled Ceph, so a
# Python patch is tested in minutes, not after a 2 h build. Mirrors upstream's tox setup (src/cephadm/tox.ini, src/pybind/mgr/tox.ini).
{
  pkgs,
  # one track of nix/pkgs/ceph
  ceph,
  # tentacle or umbrella: selects the deselect.txt lines
  track,
}:
let
  python = ceph.pythonEnv.python;
  # the version src/cephadm/tox.ini pins (nixpkgs has 6.x)
  pyfakefs = python.pkgs.pyfakefs.overridePythonAttrs (old: rec {
    version = "5.3.5";
    src = python.pkgs.fetchPypi {
      pname = "pyfakefs";
      inherit version;
      hash = "sha256-fNxQCzWiFMt6YU4ZQFQ6zGZQ5pqUrHbjDzPJNzvZz5A=";
    };
    doCheck = false;
  });
  env = python.withPackages (
    ps:
    with ps;
    [
      # src/cephadm/tox.ini and zipapp-reqs.txt
      pytest
      mock
      pyyaml
      jinja2
      markupsafe
      # src/ceph-volume/tox.ini (pytest, pyfakefs) and what ceph_volume.util.encryption imports
      packaging
      # src/pybind/mgr/requirements.txt and requirements-required.txt (what the cephadm module imports)
      asyncssh
      bcrypt
      cheroot
      cherrypy
      cryptography
      jsonpatch
      kubernetes
      natsort
      pecan
      prettytable
      pyopenssl
      requests
      requests-mock
      urllib3
      werkzeug
    ]
    ++ [ pyfakefs ]
  );
in
pkgs.runCommand "cephadm-pytest-${ceph.version}"
  {
    nativeBuildInputs = [
      env
      pkgs.systemd # `check-host` looks for systemctl
      pkgs.lvm2 # `check-host` looks for lvcreate
    ];
  }
  ''
    # a writable copy of the parts the tests import (the whole source tree is large)
    mkdir -p work/src
    cd work/src
    cp -r --no-preserve=mode ${ceph.src}/src/{cephadm,ceph-volume,python-common,pybind} .

    # deselect file: "<track|all> <suite> <test id> # reason", suite is cephadm, ceph-volume or mgr
    deselect() {
      awk -v t=${track} -v s="$1" '($1 == t || $1 == "all") && $2 == s { sub(/[ \t]*#.*/, ""); print $3 }' ${./cephadm-pytest-deselect.txt} \
        | sed 's/^/--deselect=/'
    }

    export HOME=$TMPDIR
    export PYTHONDONTWRITEBYTECODE=1

    # run the three suites, then fail if any did
    failed=0

    pushd cephadm
    PYTHONPATH=$PWD/..:$PWD/../python-common     pytest -p no:cacheprovider -v $(deselect cephadm) tests || failed=1
    popd

    # ceph-volume: only the files of process.call (0063) and dm-crypt. test_encryption.py is touched by no patch: it
    # guards the process.call() callers on the dm-crypt path that 0063 changes. Most of the rest reads the build host's
    # /sys/block or runs lsblk and nsenter, which the sandbox lacks (68 failures on 20.2.5 in the first run).
    pushd ceph-volume
    PYTHONPATH=$PWD:$PWD/../python-common pytest -p no:cacheprovider -v $(deselect ceph-volume) ceph_volume/tests/test_process.py ceph_volume/tests/util/test_encryption.py || failed=1
    popd

    # tests/test_crash.py and tests/test_prometheus_engine_restart.py come with ceph-nix patches 0010 and 0030, which both
    # tracks carry: they must exist
    pushd pybind/mgr
    UNITTEST=true PYTHONPATH=$PWD/..:$PWD/../../python-common     pytest -p no:cacheprovider -v $(deselect mgr) cephadm/tests orchestrator/tests smb/tests tests/test_crash.py tests/test_prometheus_engine_restart.py || failed=1
    popd

    [ $failed = 0 ]
    touch $out
  ''
