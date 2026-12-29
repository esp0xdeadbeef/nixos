{ inputs
, config
, lib
, name
, relativeRepo
, profiles
, ...
}:
let
  hostName = name;
  installDisk = "/dev/vda";
  nebulaSopsFile = relativeRepo.sourcePath "secrets/s-gamma.yaml";
in
{
  networking.hostName = lib.mkForce hostName;

  # s-gamma offloads to the whole builder fleet (it is a server, not an
  # interactive laptop), so it keeps the default `server` class and does not
  # drop the laptop builders.
  local.nix.remoteBuilderClient.class = "server";

  imports = [
    inputs.disko.nixosModules.disko
    profiles.nixos.mail.mailbox-sets
    profiles.nixos.network.nebula-mesh
    # Same public-edge role as s-delta; stays disabled until this host's
    # runtime SOPS document carries the edge route/TLS keys, then enable it
    # without depending on k3s agent membership.
    profiles.nixos.network.edge-ingress
    profiles.nixos.users.deadbeef-ssh
    profiles.nixos.nix.remote-builder-client
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.backup.offsite-target

    ./base.nix
    ./github-token.nix
    ./impermanence.nix
    ./network.nix
    ./packages.nix
    ./cert.nix
    ./dns.nix
    ./hardware.nix
    ./health.nix
    ./mail.nix
    ./meet.nix
    ./ssh.nix
    ./upgrade.nix
    ./web.nix

    (import ./disko.nix {
      disk = installDisk;
    })

    (import ./boot.nix {
      inherit installDisk;
    })
  ];

  # Offsite encrypted etcd snapshot receiver on the private Nebula mesh address.
  local.backup.offsiteTarget = {
    enable = true;
    bindAddress = "100.64.0.15";
    port = 48730;
  };

  local.mail.mailboxSets = {
    enable = true;
    # Discover every hosted mailbox set secret. The account allow-list remains
    # explicit so external client-only credentials never reach this server.
    names = profiles.mail.inventory.edgeMailboxSets;
    accountNames = profiles.mail.inventory.hostedMailAccounts;
  };

  sops.secrets = lib.genAttrs [
    "nebula-ca-crt"
    "nebula-host-crt"
    "nebula-host-key"
    "nebula-lighthouse-public-ip"
    "nebula-cobalt-lighthouse-public-ip"
  ]
    (_: {
      sopsFile = nebulaSopsFile;
    });

  system.stateVersion = "26.05";
}
