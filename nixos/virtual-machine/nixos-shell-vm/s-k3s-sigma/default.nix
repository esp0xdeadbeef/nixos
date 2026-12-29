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

  # An agent needs the cluster's node token; it is a secret, so it comes from
  # SOPS rather than being embedded in the store path of a flag.
  # The mesh identity comes from this host's own SOPS document; without these
  # declarations nebula has no certificate and therefore no route to the server.
  sops.secrets = lib.genAttrs [
    "nebula-cluster-ca-crt"
    "nebula-cluster-host-crt"
    "nebula-cluster-host-key"
    "nebula-cluster-lighthouse-endpoint"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma.yaml";
    });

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

  # s-k3s-sigma and s-k3s-tau share the same NAT/VPN egress IP. With both
  # Nebula instances bound to UDP 4242, the lighthouse cannot demultiplex the
  # replies and only one tunnel survives. Use a distinct listen port here.
  local.network.nebula-cluster.listenPort = 4243;

  local.k3s = {
    enable = true;
    role = "server";
    etcdCluster = "shared";
    tlsSans = [ "100.66.0.22" ];
    # tokenFile comes from the k3s profile, which reads the shared cluster token
    # (secrets/k3s-cluster.yaml).
  };


  imports = [
    profiles.nixos.ssh.authorized-keys-cleanup
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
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
