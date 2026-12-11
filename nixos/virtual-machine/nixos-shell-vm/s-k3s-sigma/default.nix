# k3s agent (second node) as a guest of s-sigma.
#
# Agent, not a second server: with two nodes an embedded-etcd quorum has zero
# fault tolerance, so it becomes a voter when a third node exists, not before.
{ relativeRepo
, inputs
, lib
, profiles
, ...
}:
{
  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.network.nebula-mesh
    profiles.nixos.containers.k3s
  ];

  sops.secrets = lib.genAttrs [
    "nebula-ca-crt"
    "nebula-host-crt"
    "nebula-host-key"
    "nebula-lighthouse-public-ip"
    "nebula-cobalt-lighthouse-public-ip"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma.yaml";
    });

  local.k3s = {
    enable = true;
    role = "agent";
    serverAddr = "https://100.64.0.21:6443";
    tlsSans = [ "100.64.0.22" ];
  };
}
