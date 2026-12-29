{ relativeRepo
, lib
, config
, profiles
, pkgs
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
  _module.args.vmRoot = vmRoot;

  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";
  sops.age.sshKeyPaths = lib.mkForce [ ];
  sops.useSystemdActivation = true;

  systemd.services.generate-persist-ssh-host-keys = {
    description = "Generate the persistent SSH host key on first boot";
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    path = [ (lib.getExe' pkgs.openssh "ssh-keygen") (lib.getExe' pkgs.coreutils "install") ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      install -d -m 0700 /persist/etc/ssh
      if [ ! -s /persist/etc/ssh/ssh_host_ed25519_key ]; then
        ssh-keygen -q -t ed25519 -N "" -f /persist/etc/ssh/ssh_host_ed25519_key
        chmod 0600 /persist/etc/ssh/ssh_host_ed25519_key
      fi
    '';
  };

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

  networking.firewall.trustedInterfaces = [ "nebula.testing" ];

  local.network.nebula-clusters.testing = {
    enable = true;
    listenPort = 4248;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma-testing.yaml";
  };

  local.k3s = {
    enable = true;
    role = "server";
    tlsSans = [ "100.68.0.21" ];
    datastore = "external-etcd";
    etcdCluster = "testing";
    ingress.enable = true;
    tokenSecretFile = relativeRepo.sourcePath "secrets/k3s-testing-cluster.yaml";
    tokenSecretKey = "k3s/token";
    encryptionConfigSecretFile = relativeRepo.sourcePath "secrets/k3s-testing-cluster.yaml";
    encryptionConfigSecretKey = "k3s/encryption_config";
  };


  local.k3sContexts = {
    enable = true;
    environment = "testing";
    site = "neon";
  };

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    profiles.nixos.network.nebula-cluster
    ../s-k3s-tau/ingress.nix
  ];

  system.stateVersion = "26.11";
}
