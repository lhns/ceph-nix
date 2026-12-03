# nixpkgs' certifi 2026.01.04 is flagged for the emSign roots (CVE-2026-144304, fixed in 2026.10.18). nixpkgs' certifi
# links its cacert.pem to the cacert package, so this only moves the package to a release without the flagged bundle.
# Applied to every Python of nixpkgs (a stray Python package set in the image kept the old one when only the Ceph
# scope's python312 was overridden). Drop it once nixpkgs' certifi is at 2026.10.18 or newer.
final: prev:
let
  inherit (final) lib;
in
{
  pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
    (
      _pyFinal: pyPrev:
      {
        certifi = pyPrev.certifi.overridePythonAttrs (_old: rec {
          version = "2026.10.23";
          src = final.fetchFromGitHub {
            owner = "certifi";
            repo = "python-certifi";
            rev = version;
            hash = "sha256-uESJgC07To+bUePmwi180SCtAzAZkmEn1UolTWpB4X0=";
          };
        });
      }
      # Everything on certifi gets rebuilt, test dependencies included, and some of those tests fail in the build
      # sandbox (rich, anyio, ...). The direct dependents' tests are what pull those in, so they are skipped.
      // lib.genAttrs (lib.filter (n: pyPrev ? ${n}) [
        "requests"
        "requests-oauthlib"
        "kubernetes"
        "google-auth"
        "influxdb"
        "sphinx"
        "sphinxcontrib-websupport"
      ]) (n: pyPrev.${n}.overridePythonAttrs { doCheck = false; })
    )
  ];
}
