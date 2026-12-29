{ inputs
, lib
, name
, config
, relativeRepo
, profiles
, pkgs
, ...
}:
let
  hostName = name;
  # Hetzner cloud exposes the boot disk as /dev/sda (virtio-scsi).
  installDisk = "/dev/sda";
  nebulaSopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
  sharedEtcd = profiles.nixos.containers.k3s-clusters.shared;
  sharedMember = lib.findFirst (member: member.name == "s-delta")
    (throw "s-delta is not a member of the shared etcd cluster")
    sharedEtcd.members;
  prodEtcd = profiles.nixos.containers.k3s-clusters.prod;
  prodMember = lib.findFirst (member: member.name == "s-delta-prod")
    (throw "s-delta-prod is not a member of the prod etcd cluster")
    prodEtcd.members;
in
{
  networking.hostName = lib.mkForce hostName;

  # A copy of s-gamma that keeps only what an ingress needs. The services are
  # still in this directory -- turning one on is an import line, not a rewrite
  # -- but they must not run twice: two MX records, two authoritative DNS
  # servers and two /var/vmail trees are how mail gets corrupted. See README.md.
  imports = [
    inputs.disko.nixosModules.disko
    profiles.nixos.network.nebula-cluster
    profiles.nixos.network.nebula-prod-cluster
    profiles.nixos.users.deadbeef-ssh
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.containers.k3s
    profiles.nixos.network.edge-ingress

    ./base.nix
    ./impermanence.nix
    ./network.nix
    ./packages.nix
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
    "nebula-cluster-ca-crt"
    "nebula-cluster-host-crt"
    "nebula-cluster-host-key"
    "nebula-cluster-lighthouse-endpoint"
  ]
    (_: {
      sopsFile = nebulaSopsFile;
    })
  // lib.genAttrs [
    "nebula-prod-ca-crt"
    "nebula-prod-host-crt"
    "nebula-prod-host-key"
    "nebula-prod-lighthouse-endpoint"
  ]
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/s-delta-prod-nebula.yaml";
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
  local.network.nebula-cluster.isLighthouse = true;
  local.network.nebula-prod-cluster = {
    enable = true;
    isLighthouse = true;
    listenPort = 4246;
  };

  # Always-on third etcd voter for the shared cluster, plus a tainted
  # ingress-only k3s agent: no ordinary workloads run on this 1 GB VPS, only
  # the k3s-managed Traefik ingress node that the local nginx edge dials.
  local.etcd.shared = {
    enable = true;
    serviceName = "etcd";
    memberName = sharedMember.name;
    ip = sharedMember.ip;
    clientPort = sharedMember.clientPort;
    peerPort = sharedMember.peerPort;
    dataDir = "/var/lib/etcd";
    initialClusterToken = sharedEtcd.initialClusterToken;
    sopsFile = relativeRepo.sourcePath sharedEtcd.sopsFile;
    secretPrefix = sharedEtcd.secretPrefix;
    nebulaService = sharedEtcd.nebulaService;
    members = sharedEtcd.members;
  };

  # The production cluster's third etcd voter shares this host with the shared
  # cluster's member, so it has its own ports, credentials, token and data dir.
  local.etcd.prod = {
    enable = true;
    serviceName = "etcd-prod";
    memberName = prodMember.name;
    ip = prodMember.ip;
    clientPort = prodMember.clientPort;
    peerPort = prodMember.peerPort;
    dataDir = "/persist/var/lib/etcd-prod";
    initialClusterToken = prodEtcd.initialClusterToken;
    sopsFile = relativeRepo.sourcePath prodEtcd.sopsFile;
    secretPrefix = prodEtcd.secretPrefix;
    nebulaService = prodEtcd.nebulaService;
    members = prodEtcd.members;
  };

  local.k3s = {
    enable = true;
    role = "agent";
    # The agent discovers the remaining API servers from whichever one it
    # joins; sigma is the always-preferred control-plane endpoint.
    serverAddr = "https://100.66.0.22:6443";
    tlsSans = [ "100.66.0.20" ];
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
  # Containerd on this k3s agent must mirror the public registry hostname to
  # the in-cluster registry Service; otherwise pods on s-delta try to pull via
  # the public edge (hairpin/IPv6 failure). The domain/namespace map is SOPS
  # data so no domain or namespace literal lives in Nix.
  systemd.services.k3s.preStart = lib.mkAfter ''
    set -euo pipefail
    routes_file=${lib.escapeShellArg config.sops.secrets.context_edge_routes.path}
    for _ in $(seq 1 30); do
      [ -r "$routes_file" ] && break
      sleep 1
    done
    if [ ! -r "$routes_file" ]; then
      echo "context edge routes secret is not readable: $routes_file" >&2
      exit 1
    fi
    install -d -m 0755 /etc/rancher/k3s
    tmp="$(mktemp /etc/rancher/k3s/registries.yaml.XXXXXX)"
    trap 'rm -f "$tmp"' EXIT
    ${pkgs.python3}/bin/python3 ${./render-k3s-registry-mirrors.py} "$routes_file" > "$tmp"
    chmod 0644 "$tmp"
    mv -f "$tmp" /etc/rancher/k3s/registries.yaml
  '';

  system.stateVersion = "26.05";
}
