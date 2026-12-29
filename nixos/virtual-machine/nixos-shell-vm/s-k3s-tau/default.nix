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
  local.ssh.authorizedKeysCleanup.enable = true;

  # Without this the sops-nix installer unit is never generated and
  # /run/secrets stays empty, so every SOPS-backed service waits forever.
  # The VM manager boots the kernel/initrd straight from the store, so a
  # bootloader is neither needed nor installable: grub-install fails on the
  # virtio root and that failure discards the whole activation, which is why
  # no in-guest switch ever took effect.
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  # Activation-script mode cannot install secrets on an impermanent guest, and
  # the service that does it only exists when this is on.
  sops.useSystemdActivation = true;
  # The persistent root SSH key is the standard sops age identity.
  sops.age.sshKeyPaths = [ "/persist/root/.ssh/id_ed25519" ];


  local.k3sContexts = {
    enable = true;
    environment = "preprod";
    site = "neon";
  };

  imports = [
    profiles.nixos.ssh.authorized-keys-cleanup
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.network.nebula-cluster
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    ./web.nix
    ./autopersist.nix
    ./acme-dns.nix
    ./pages.nix
    ./mail.nix
    ./ingress.nix
  ];

  # This guest rides VLAN 4 (the LAN behind the VPN gateway) instead of the
  # base host-config's default VLAN 2. The host-config still creates the VLAN 2
  # bridge/interface; only its L3 configuration is turned off.
  systemd.network.networks."30-vlan2".networkConfig = {
    DHCP = lib.mkForce "no";
    IPv6AcceptRA = lib.mkForce "no";
    LinkLocalAddressing = lib.mkForce "no";
  };
  systemd.network.networks."30-vlan4".networkConfig = {
    DHCP = lib.mkForce "ipv4";
    IPv6AcceptRA = lib.mkForce "yes";
    LinkLocalAddressing = lib.mkForce "ipv6";
  };

  local.network.nebula-clusters.preprod = {
    enable = true;
    listenPort = 4242;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
  };

  local.k3s = {
    enable = true;
    role = "server";
    etcdCluster = "preprod";
    ingress.enable = true;
    # The API is dialled over the mesh; this is the address agents join with.
    tlsSans = [ "100.66.0.21" ];
  };
}
