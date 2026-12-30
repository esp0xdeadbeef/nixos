# Cobalt-site dedicated isolated k3s cluster node.
#
# One host-independent k3s server image shape, embedded datastore (no shared
# etcd/API/L2 with the neon prod/preprod/testing clusters), own cobalt overlay
# subnet, own runtime SOPS join key/CA/encryption/domain/backup material. The
# k3s profile's secret preflight fails closed when any material is missing; the
# identity fence prevents two active instances with the same node identity.
{ config, lib, profiles, relativeRepo, pkgs, ... }:
{
  imports = [
    profiles.nixos.nixos-shell-host.common
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    profiles.nixos.containers.k3s-supply
  ];

  local.nixosShellHost.secrets.enable = false;
  local.users.primary.name = "deadbeef";
  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    extraGroups = [ "wheel" ];
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;
  networking.hostName = "s-k3s-cobalt";

  sops.useSystemdActivation = true;
  sops.age.sshKeyPaths = [ "/persist/root/.ssh/id_ed25519" ];

  # Runtime-only cluster material; operator provisions this SOPS schema. If any
  # file is absent/empty, k3s-secret-preflight stops before k3s starts. The
  # schema file is not committed until the operator provisions it, so skip the
  # eval-time sops file check only while it is absent; the systemd unit still
  # fails closed at runtime if the material is absent.
  sops.validateSopsFiles = relativeRepo.exists "secrets/k3s-cobalt-cluster.yaml";
  sops.secrets = {
    k3s_cobalt_token.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_encryption.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_ca.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_domains.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_backup.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_allowlist.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
    k3s_cobalt_supply.sopsFile = relativeRepo.sourcePathMaybeMissing "secrets/k3s-cobalt-cluster.yaml";
  };

  # Basic isolated VM networking (no shared neon VLAN/bridge membership).
  networking.useNetworkd = true;
  networking.useDHCP = false;
  systemd.network.enable = true;
  systemd.network.networks."10-eth0".networkConfig.DHCP = "yes";

  # Runtime overlay service: reads operator SOPS-materialized overlay CA/cert/
  # key/endpoint; fail-closed when any is missing.
  networking.firewall.allowedUDPPorts = [ 4243 ];
  systemd.services.nebula-cobalt = {
    description = "Isolated cobalt-site Nebula overlay";
    wantedBy = [ "multi-user.target" ];
    before = [ "k3s.service" ];
    path = [ pkgs.nebula pkgs.coreutils pkgs.gnugrep ];
    serviceConfig = {
      Type = "simple";
      Restart = "always";
      AmbientCapabilities = [ "CAP_NET_ADMIN" ];
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
    };
    script = ''
      set -euo pipefail
      for f in /run/secrets/k3s-cobalt-nebula-ca.crt /run/secrets/k3s-cobalt-nebula.crt /run/secrets/k3s-cobalt-nebula.key /run/secrets/k3s-cobalt-nebula-endpoint; do
        if [ ! -r "$f" ] || [ ! -s "$f" ]; then
          echo "nebula-cobalt: missing overlay secret material: $f" >&2
          exit 1
        fi
      done
      install -d -m 0700 /run/nebula-cobalt
      umask 077
      cat > /run/nebula-cobalt/config.json <<JSON
      {
        "pki": {
          "ca": "/run/secrets/k3s-cobalt-nebula-ca.crt",
          "cert": "/run/secrets/k3s-cobalt-nebula.crt",
          "key": "/run/secrets/k3s-cobalt-nebula.key"
        },
        "static_host_map": {},
        "lighthouse": { "am_lighthouse": false, "hosts": ["100.69.0.20"] },
        "listen": { "host": "0.0.0.0", "port": 4243 },
        "punchy": { "punch": true },
        "tun": { "dev": "nebula.cobalt" }
      }
      JSON
      exec nebula -config /run/nebula-cobalt/config.json
    '';
  };

  local.k3s = {
    enable = true;
    role = "server";
    datastore = "embedded";
    etcdCluster = "cobalt";
    flannelInterface = "nebula.cobalt";
    nebulaService = "nebula-cobalt.service";
    nodeName = "s-k3s-cobalt";
    tlsSans = [ "100.69.0.21" ];
    ingress.enable = true;
    runtimeSecrets = {
      enable = true;
      tokenFile = config.sops.secrets.k3s_cobalt_token.path;
      encryptionConfigFile = config.sops.secrets.k3s_cobalt_encryption.path;
      caFile = config.sops.secrets.k3s_cobalt_ca.path;
    };
  };

  local.k3sContexts = {
    enable = true;
    environment = "prod";
    site = "cobalt";
    domainSecretFile = config.sops.secrets.k3s_cobalt_domains.path;
    backupSecretFile = config.sops.secrets.k3s_cobalt_backup.path;
    egressAllowlistFile = config.sops.secrets.k3s_cobalt_allowlist.path;
  };

  local.k3sSupply = {
    enable = true;
    environment = "prod";
    prodOffline = true;
    contractFile = config.sops.secrets.k3s_cobalt_supply.path;
    supplyLayer = "s-sigma";
  };

  # One dedicated isolated VM; resource bounds keep it off the neon cluster
  # paths and s-nodus router/AP/Tang host.
  virtualisation.cores = 4;
  virtualisation.memorySize = 8192;
  virtualisation.diskSize = 40960;
  virtualisation.writableStoreUseTmpfs = false;
  system.stateVersion = "26.11";
}
