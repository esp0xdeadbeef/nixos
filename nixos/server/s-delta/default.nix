{ inputs
, lib
, name
, config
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
    profiles.nixos.containers.k3s

    ./base.nix
    ./impermanence.nix
    ./network.nix
    ./packages.nix
    ./ingress.nix
    ./dns.nix
    ./relay.nix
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
    })
  // {
    "s-delta-k3s-token" = {
      sopsFile = relativeRepo.sourcePath "secrets/s-delta-runtime.yaml";
      key = "k3s-cluster-token";
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "k3s.service" ];
    };
  };

  local.ingress.enable = true;

  # Third etcd voter, on its own always-on failure domain, plus a tainted
  # ingress-only k3s agent: no ordinary workloads run on this 1 GB VPS, only
  # the k3s-managed Traefik ingress node that the local nginx edge dials.
  local.etcd = {
    enable = true;
    name = "s-delta";
    ip = "100.64.0.20";
    dataDir = "/var/lib/etcd";
  };

  local.k3s = {
    enable = true;
    role = "agent";
    # The agent discovers the remaining API servers from whichever one it
    # joins; sigma is the always-preferred control-plane endpoint.
    serverAddr = "https://100.64.0.22:6443";
    tlsSans = [ "100.64.0.20" ];
    stateRoot = "/persist";
    tokenFile = config.sops.secrets."s-delta-k3s-token".path;
  };

  services.k3s.nodeLabel = [
    "ingress-node=true"
    # ServiceLB allow-list mode: only this public edge node should run
    # LoadBalancer svclb hostPort pods (see k3s networking-services docs).
    "svccontroller.k3s.cattle.io/enablelb=true"
  ];
  services.k3s.nodeTaint = [ "ingress=true:NoSchedule" ];

  # The certificate still lives on this box (lego wrote it); the vhost terminates
  # TLS here and proxies plain HTTP to the local k3s ingress node, so the private
  # key never has to exist in the cluster yet.
  local.ingress.tls = {
    enable = true;
    certificate = "/var/lib/acme/ingress/fullchain.pem";
    certificateKey = "/var/lib/acme/ingress/key.pem";
  };

  # Besides the host's existing persisted ACME/knot/etcd state, /persist also
  # carries the k3s agent state (containerd, node credential, rancher data).
  # This host owns no mail, no DNS zones and no site content. See impermanence.nix.
  system.stateVersion = "26.05";
}
