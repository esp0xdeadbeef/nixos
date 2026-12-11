# k3s control plane for the cluster, as a guest of s-tau.
#
# A VM rather than k3s-on-the-host on purpose: the cluster's storage, containerd
# images and kubelet state are then one block device that can be snapshotted and
# backed up, instead of being interleaved with the build host's own store.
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
    ./web.nix
    ./acme-dns.nix
    ./pages.nix
    ./mail.nix
  ];

  sops.secrets = lib.genAttrs [
    "nebula-ca-crt"
    "nebula-host-crt"
    "nebula-host-key"
    "nebula-lighthouse-public-ip"
    "nebula-cobalt-lighthouse-public-ip"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    });

  local.k3s = {
    enable = true;
    role = "server";
    ingress.enable = true;
    # The API is dialled over the mesh; this is the address agents join with.
    tlsSans = [ "100.64.0.21" ];
  };
}
