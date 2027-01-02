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
  preprodEtcd = profiles.nixos.containers.k3s-clusters.preprod;
  preprodMember = lib.findFirst (member: member.name == "s-delta")
    (throw "s-delta is not a member of the preprod etcd cluster")
    preprodEtcd.members;
  prodEtcd = profiles.nixos.containers.k3s-clusters.prod;
  prodMember = lib.findFirst (member: member.name == "s-delta-prod")
    (throw "s-delta-prod is not a member of the prod etcd cluster")
    prodEtcd.members;
  testingEtcd = profiles.nixos.containers.k3s-clusters.testing;
  testingMember = lib.findFirst (member: member.name == "s-delta-testing")
    (throw "s-delta-testing is not a member of the testing etcd cluster")
    testingEtcd.members;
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
    profiles.nixos.network.nebula-mesh-lighthouse
    profiles.nixos.users.deadbeef-ssh
    inputs.sops-nix.nixosModules.sops
    profiles.nixos.containers.k3s
    profiles.nixos.network.edge-ingress
    profiles.nixos.network.edge-dns

    ./base.nix
    ./impermanence.nix
    ./network.nix
    ./packages.nix
    ./dns.nix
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

  # The preprod etcd member shares this host with the prod and testing
  # members, so each has its own overlay service, credentials and ports.
  sops.secrets = lib.genAttrs [
    "nebula-ca-crt"
    "nebula-host-crt"
    "nebula-host-key"
    "nebula-lighthouse-crt"
    "nebula-lighthouse-key"
    "nebula-lighthouse-public-ip"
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
  local.edgeDns = {
    enable = true;
    runtimeSopsFile = relativeRepo.sourcePath "secrets/s-delta-runtime.yaml";
  };

  # s-delta's preprod overlay address is also the host's own tracked name;
  # resolve it through the host resolver, never by adding a mesh DNS listener.
  networking.hosts.${config.local.etcd.preprod.ip} = [ "s-delta" "s-delta.preprod" ];

  # The preprod trust-zone overlay already owns UDP 4242 on this host; keep
  # the dedicated nebula.mesh lighthouse on the old mesh lighthouse port 4255.
  local.network.nebula-mesh-lighthouse.listenPort = 4255;

  # This public edge is a member of all three trust-zone overlays: it is the
  # lighthouse/relay for each and the always-on third etcd voter. The same
  # role is deployable on s-gamma.
  local.network.nebula-clusters = {
    preprod = {
      enable = true;
      isLighthouse = true;
      listenPort = 4242;
      sopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
    };
    prod = {
      enable = true;
      isLighthouse = true;
      listenPort = 4246;
      sopsFile = relativeRepo.sourcePath "secrets/s-delta-prod-nebula.yaml";
    };
    testing = {
      enable = true;
      isLighthouse = true;
      listenPort = 4247;
      sopsFile = relativeRepo.sourcePath "secrets/s-delta-testing-nebula.yaml";
    };
  };

  # Always-on third etcd voter for the preprod cluster, plus a tainted
  # ingress-only k3s agent: no ordinary workloads run on this 1 GB VPS, only
  # the k3s-managed Traefik ingress node that the local nginx edge dials.
  local.etcd.preprod = {
    enable = true;
    serviceName = "etcd";
    memberName = preprodMember.name;
    ip = preprodMember.ip;
    clientPort = preprodMember.clientPort;
    peerPort = preprodMember.peerPort;
    dataDir = "/var/lib/etcd";
    initialClusterToken = preprodEtcd.initialClusterToken;
    sopsFile = relativeRepo.sourcePath preprodEtcd.sopsFile;
    secretPrefix = preprodEtcd.secretPrefix;
    nebulaService = preprodEtcd.nebulaService;
    members = preprodEtcd.members;
  };

  # The production cluster's third etcd voter shares this host with the preprod
  # member, so it has its own ports, credentials, token and data dir.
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

  local.etcd.testing = {
    enable = true;
    serviceName = "etcd-testing";
    memberName = testingMember.name;
    ip = testingMember.ip;
    clientPort = testingMember.clientPort;
    peerPort = testingMember.peerPort;
    dataDir = "/persist/var/lib/etcd-testing";
    initialClusterToken = testingEtcd.initialClusterToken;
    sopsFile = relativeRepo.sourcePath testingEtcd.sopsFile;
    secretPrefix = testingEtcd.secretPrefix;
    nebulaService = testingEtcd.nebulaService;
    members = testingEtcd.members;
  };

  local.k3s = {
    enable = true;
    role = "agent";
    # The agent remains in the preprod cluster; the public edge itself can
    # reach all three clusters over their own overlays.
    serverAddr = "https://100.66.0.22:6443";
    tlsSans = [ "100.66.0.20" ];
    etcdCluster = "preprod";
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
