# The ports of cephadm's firewalld services (ADR 0021), in one place: cephadm-firewall.nix decides from them whether a
# service counts as declared and words the shim's warning, and ceph-host.nix names them in the message of the removed
# openFirewall option. Plain data and string helpers: `import ./cephadm-ports.nix { inherit lib; }`.
{ lib }:
rec {
  # service name (as cephadm passes it to firewall-cmd) -> TCP port ranges
  servicePorts = {
    ceph-mon = [
      {
        from = 3300;
        to = 3300;
      }
      {
        from = 6789;
        to = 6789;
      }
    ];
    ceph = [
      {
        from = 6800;
        to = 7300;
      }
    ];
    nfs = [
      {
        from = 2049;
        to = 2049;
      }
    ];
  };

  showRange = r: if r.from == r.to then toString r.from else "${toString r.from}-${toString r.to}";

  # "3300 and 6789", "6800-7300"
  show = service: lib.concatStringsSep " and " (map showRange servicePorts.${service});

  # What the shim logs when cephadm adds a service whose ports the host did not declare
  undeclared =
    service:
    let
      ranges = servicePorts.${service};
      single = lib.length ranges == 1 && (lib.head ranges).from == (lib.head ranges).to;
      option = if lib.all (r: r.from == r.to) ranges then "allowedTCPPorts" else "allowedTCPPortRanges";
    in
    "${lib.concatStringsSep " and " (map (r: "${showRange r}/tcp") ranges)} ${
      if single then "is" else "are"
    } not declared; declare ${if single then "it" else "them"} in networking.firewall.${option}";
}
