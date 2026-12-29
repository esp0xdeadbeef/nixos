{ relativeRepo
, lib
, config
, profiles
, ...
}:
let
  vmRoot =
    let
      file = __curPos.file;
    in
    builtins.dirOf file;
in
{
  local.ssh.authorizedKeysCleanup.enable = true;

  _module.args.vmRoot = vmRoot;

  # The role lives here, the wiring lives in the profile: there is no reason for
  # a one-option file when `profiles.nixos.containers.k3s` already exists.
  # Same as the server guest: the manager boots the kernel directly.
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  # Same sops wiring as the server guest: without the systemd activation mode no
  # installer unit is generated and /run/secrets stays empty.  The persistent
  # root SSH key is the standard sops age identity.
  sops.age.sshKeyPaths = [ "/persist/root/.ssh/id_ed25519" ];
  sops.useSystemdActivation = true;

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

  # s-k3s-sigma and s-k3s-tau share the same NAT/VPN egress IP, so each
  # Nebula instance needs a distinct listen port.
  local.network.nebula-clusters.preprod = {
    enable = true;
    listenPort = 4243;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma.yaml";
  };

  local.k3s = {
    enable = true;
    role = "server";
    etcdCluster = "preprod";
    tlsSans = [ "100.66.0.22" ];
  };



  local.k3sContexts = {
    enable = true;
    environment = "preprod";
    site = "neon";
  };

  imports = [
    profiles.nixos.ssh.authorized-keys-cleanup
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    # Both servers run the same runtime sync, so either surviving VM can render
    # manifests and has the admin-app image in its local containerd store.
    ../s-k3s-tau/autopersist.nix
    # Keep the Traefik DaemonSet manifests owned by both servers rather than
    # only the tau host image, so a sigma-only restart still reconciles them.
    ../s-k3s-tau/ingress.nix
    # Mail workload manifests + SOPS secret declarations are shared with tau so
    # either server can run the pod after failover.
    ../s-k3s-tau/mail.nix
    # The agent reaches the control plane over the mesh, so the mesh profile has
    # to be imported here as well -- without it there is no nebula unit, no mesh
    # address and k3s can never connect.
    profiles.nixos.network.nebula-cluster
  ];
}
