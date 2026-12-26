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

  sops.secrets = lib.genAttrs [
    "nebula-prod-ca-crt"
    "nebula-prod-host-crt"
    "nebula-prod-host-key"
    "nebula-prod-lighthouse-endpoint"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-k3s-sigma-prod.yaml";
    });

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

  local.network.nebula-prod-cluster = {
    enable = true;
    listenPort = 4244;
  };

  services.k3s.nodeLabel = [ "ingress-node=true" ];

  local.k3s = {
    enable = true;
    role = "server";
    tlsSans = [ "100.67.0.23" ];
    datastore = "embedded";
    flannelInterface = "nebula.prod";
    ingress.enable = true;
    tokenSecretFile = relativeRepo.sourcePath "secrets/k3s-prod-cluster.yaml";
    tokenSecretKey = "k3s/token";
    encryptionConfigSecretFile = relativeRepo.sourcePath "secrets/k3s-prod-cluster.yaml";
    encryptionConfigSecretKey = "k3s/encryption_config";
  };

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.containers.k3s
    profiles.nixos.network.nebula-prod-cluster
    ../s-k3s-tau/ingress.nix
    ./autopersist.nix
  ];

  system.stateVersion = "26.11";
}
