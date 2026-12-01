# Python unit tests of cephadm (src/cephadm/tests) and of the mgr cephadm module (src/pybind/mgr/cephadm/tests), run on
# the patched Ceph source of a track (`ceph.src`, an applyPatches over the release tarball). Needs no compiled Ceph, so a
# Python patch is tested in minutes, not after a 2 h build. Mirrors upstream's tox setup (src/cephadm/tox.ini, src/pybind/mgr/tox.ini).
{
  pkgs,
  # one track of nix/pkgs/ceph
  ceph,
}:
let
  python = ceph.pythonEnv.python;
  env = python.withPackages (
    ps: with ps; [
      # src/cephadm/tox.ini and zipapp-reqs.txt
      pytest
      pyfakefs
      mock
      pyyaml
      jinja2
      markupsafe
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
  );
in
pkgs.runCommand "cephadm-pytest-${ceph.version}" { nativeBuildInputs = [ env ]; } ''
  # a writable copy of the parts the tests import (the whole source tree is large)
  mkdir -p work/src
  cd work/src
  cp -r --no-preserve=mode ${ceph.src}/src/{cephadm,python-common,pybind} .

  # deselect.txt: "<suite> <test id> # reason", suite is cephadm or mgr
  deselect() {
    awk -v s="$1" '$1 == s { sub(/[ \t]*#.*/, ""); print $2 }' ${./cephadm-pytest-deselect.txt} \
      | sed 's/^/--deselect=/'
  }

  export HOME=$TMPDIR
  export PYTHONDONTWRITEBYTECODE=1

  (
    cd cephadm
    export PYTHONPATH=$PWD/..:$PWD/../python-common
    pytest -p no:cacheprovider -v $(deselect cephadm) tests
  )

  (
    cd pybind/mgr
    export UNITTEST=true
    export PYTHONPATH=$PWD/..:$PWD/../../python-common
    pytest -p no:cacheprovider -v $(deselect mgr) cephadm/tests
  )

  touch $out
''
