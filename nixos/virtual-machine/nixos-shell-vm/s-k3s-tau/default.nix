# k3s control plane for the cluster, as a guest of s-tau.
#
# A VM rather than k3s-on-the-host on purpose: the cluster's storage, containerd
# images and kubelet state are then one block device that can be snapshotted and
# backed up, instead of being interleaved with the build host's own store.
{ config
, pkgs
, relativeRepo
, inputs
, lib
, profiles
, ...
}:
{
  # Without this the sops-nix installer unit is never generated and
  # /run/secrets stays empty, so every SOPS-backed service waits forever.
  # The VM manager boots the kernel/initrd straight from the store, so a
  # bootloader is neither needed nor installable: grub-install fails on the
  # virtio root and that failure discards the whole activation, which is why
  # no in-guest switch ever took effect.
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";
  # Activation-script mode cannot install secrets on an impermanent guest, and
  # the service that does it only exists when this is on.
  sops.useSystemdActivation = true;
  # There is no ssh host key at the default path on this guest; the age key is
  # the identity sops-nix should use.
  sops.age.sshKeyPaths = [ ];

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.network.nebula-mesh
    profiles.nixos.containers.k3s
    ./web.nix
    ./admin-app.nix
    ./acme-dns.nix
    ./pages.nix
    ./mail.nix
    ./ingress.nix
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

  # The operator admin area and the per-client areas. Hostnames come from SOPS
  # (`web_domains`), so the Ingress is rendered at activation.
  #
  # The image is built by this repository (`pkgs/admin-app`) and imported into
  # this node's containerd at activation, so the deployment manifest and the
  # code it runs are the same commit -- no registry, no kubectl step. The pod is
  # pinned to this node because only this node imports the image.
  local.adminApp = {
    enable = true;
    imagePackage = pkgs.admin-app;
    nodeName = "s-k3s-tau";
  };
}
