{ inputs
, lib
, name
, relativeRepo
, profiles
, ...
}:
let
  hostName = name;
  # Hetzner cloud exposes the boot disk as /dev/sda (virtio-scsi).
  installDisk = "/dev/sda";
  nebulaSopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
in
{
  networking.hostName = lib.mkForce hostName;

  # A copy of s-gamma that keeps only what an ingress needs. The services are
  # still in this directory -- turning one on is an import line, not a rewrite
  # -- but they must not run twice: two MX records, two authoritative DNS
  # servers and two /var/vmail trees are how mail gets corrupted. See README.md.
  imports = [
    inputs.disko.nixosModules.disko
    profiles.nixos.network.nebula-mesh
    profiles.nixos.users.deadbeef-ssh
    inputs.sops-nix.nixosModules.sops

    ./base.nix
    ./impermanence.nix
    ./network.nix
    ./packages.nix
    ./ingress.nix
    ./tls.nix
    ./hardware.nix
    ./ssh.nix
    ./upgrade.nix

    (import ./disko.nix {
      disk = installDisk;
    })

    (import ./boot.nix {
      inherit installDisk;
    })
  ];

  # The mesh identity. Same key names as s-gamma's host file, but in this
  # host's own SOPS document: a cert is per-host, and sharing s-gamma's would
  # put two machines on one nebula address.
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

  local.ingress.enable = true;

  # No /persist state beyond the certificate cache: this host owns no mail, no
  # DNS zones and no site content. See impermanence.nix.
  system.stateVersion = "26.05";
}
