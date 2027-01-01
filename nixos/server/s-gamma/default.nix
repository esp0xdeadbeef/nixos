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
    # The edge role is imported here exactly as on s-delta. It stays disabled
    # while s-gamma serves mail/DNS/web; enabling it is the active-passive
    # switch to move the public edge to this host without rejoining any k3s
    # cluster. The overlay memberships below are what let either edge host
    # reach all three cluster ingress endpoints.
    profiles.nixos.network.nebula-cluster
    profiles.nixos.network.edge-ingress
    profiles.nixos.network.edge-deploy-target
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

  local.network.nebula-clusters = {
    preprod = {
      enable = true;
      listenPort = 4250;
      sopsFile = relativeRepo.sourcePath "secrets/s-gamma-preprod-nebula.yaml";
    };
    prod = {
      enable = true;
      listenPort = 4251;
      sopsFile = relativeRepo.sourcePath "secrets/s-gamma-prod-nebula.yaml";
    };
    testing = {
      enable = true;
      listenPort = 4252;
      sopsFile = relativeRepo.sourcePath "secrets/s-gamma-testing-nebula.yaml";
    };
  };

  local.ingress.runtimeSopsFile = relativeRepo.sourcePath "secrets/s-gamma-edge.yaml";

  # Standby portable edge role rendered on shadow ports (18080/18443/18444);
  # legacy 80/443 mail/DNS/web stay untouched until the operator-approved
  # active/passive cutover flips shadow off on one edge and stops the other.
  local.ingress.enable = true;
  local.ingress.shadow = true;
  local.edgeDeployTarget.enable = true;

  # s-gamma is a fixed-public-IPv4 lighthouse/relay on nebula.mesh, so the
  # mesh survives a stale or changing neon home-WAN endpoint.
  local.network.nebula-mesh = {
    isLighthouse = true;
    listenPort = 4255;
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


  # The edge host is a member of all three trust-zone overlays, but it must
  # not become a bridge between them (or to nebula.mesh): forwarding between
  # distinct Nebula interfaces is dropped. The edge itself may still dial each
  # cluster's ingress endpoint over that cluster's own overlay.
  networking.firewall.extraCommands = lib.mkAfter ''
    set -eu
    overlays="nebula.prod nebula.preprod nebula.testing"
    for in_if in $overlays; do
      for out_if in $overlays nebula.mesh; do
        [ "$in_if" = "$out_if" ] && continue
        iptables -C FORWARD -i "$in_if" -o "$out_if" -j DROP 2>/dev/null ||
          iptables -I FORWARD 1 -i "$in_if" -o "$out_if" -j DROP
      done
    done
    for in_if in nebula.mesh; do
      for out_if in $overlays; do
        iptables -C FORWARD -i "$in_if" -o "$out_if" -j DROP 2>/dev/null ||
          iptables -I FORWARD 1 -i "$in_if" -o "$out_if" -j DROP
      done
    done
  '';

  system.stateVersion = "26.05";
}
