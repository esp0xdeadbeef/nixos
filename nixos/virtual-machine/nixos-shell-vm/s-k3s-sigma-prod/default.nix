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

  # Dedicated SOPS identity seeded by the host into /persist. This VM never
  # receives keys for the preprod/testing cluster.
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

  networking.firewall.trustedInterfaces = [ "nebula.prod" ];

  local.network.nebula-clusters.prod = {
    enable = true;
    listenPort = 4244;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma-prod.yaml";
  };

  local.k3s = {
    enable = true;
    role = "server";
    tlsSans = [ "100.67.0.23" ];
    datastore = "external-etcd";
    etcdCluster = "prod";
    ingress.enable = true;
    tokenSecretFile = relativeRepo.sourcePath "secrets/k3s-prod-cluster.yaml";
    tokenSecretKey = "k3s/token";
    encryptionConfigSecretFile = relativeRepo.sourcePath "secrets/k3s-prod-cluster.yaml";
    encryptionConfigSecretKey = "k3s/encryption_config";
  };


  local.k3sSupply = {
    enable = true;
    environment = "prod";
    prodOffline = true;
    supplyLayer = "s-sigma";
  };

  local.k3sContexts = {
    enable = true;
    environment = "prod";
    site = "neon";
  };

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    profiles.nixos.containers.k3s-supply
    profiles.nixos.network.nebula-cluster
    ../s-k3s-tau/ingress.nix
    ../s-k3s-tau/mail.nix
    ../s-k3s-web.nix
    ./autopersist.nix
    ./home-page.nix
  ];

  services.k3s.nodeLabel = [
    "svccontroller.k3s.cattle.io/enablelb=true"
  ];

  system.stateVersion = "26.11";
}
