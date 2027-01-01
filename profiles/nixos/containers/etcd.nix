# Three-member etcd cluster shared by the k3s control plane.
#
# One member lives on s-delta (the always-on public in/egress host, etcd only —
# no kubelet or workloads), and one on each k3s server VM. Losing one k3s VM
# leaves 2/3 quorum; losing s-delta already removes public ingress.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.etcd;

  safeName = lib.replaceStrings [ "-" ] [ "_" ] cfg.name;

  secret = name: {
    sopsFile = relativeRepo.sourcePath "secrets/etcd-cluster.yaml";
    owner = "root";
    group = "etcd";
    mode = "0440";
    restartUnits = [ "etcd.service" ]
      ++ lib.optional (config.services ? k3s && config.services.k3s.enable) "k3s.service";
  };

  caPath = config.sops.secrets.etcd_ca_crt.path;
  certPath = config.sops.secrets."etcd_${safeName}_crt".path;
  keyPath = config.sops.secrets."etcd_${safeName}_key".path;
in
{
  options.local.etcd = {
    enable = lib.mkEnableOption "a member of the cluster's external etcd datastore";

    name = lib.mkOption {
      type = lib.types.str;
      description = "Member name; must match the name in initialCluster.";
    };

    ip = lib.mkOption {
      type = lib.types.str;
      description = "Mesh IPv4 address this member binds and advertises.";
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/etcd";
      description = "Persistent etcd data directory.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.name != "" && cfg.ip != "";
        message = "local.etcd: name and ip must be set.";
      }
    ];

    sops.secrets = {
      etcd_ca_crt = secret "ca";
      "etcd_${safeName}_crt" = secret "crt";
      "etcd_${safeName}_key" = secret "key";
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0700 etcd etcd -"
      "d ${dirOf cfg.dataDir}/etcd-snapshots 0700 root root -"
    ];

    services.etcd = {
      enable = true;
      inherit (cfg) name dataDir;

      listenClientUrls = [ "https://${cfg.ip}:2379" ];
      advertiseClientUrls = [ "https://${cfg.ip}:2379" ];
      listenPeerUrls = [ "https://${cfg.ip}:2380" ];
      initialAdvertisePeerUrls = [ "https://${cfg.ip}:2380" ];
      initialCluster = [
        "s-delta=https://100.66.0.20:2380"
        "s-k3s-tau=https://100.66.0.21:2380"
        "s-k3s-sigma=https://100.66.0.22:2380"
      ];
      initialClusterState = "new";
      initialClusterToken = "autopersist-etcd";

      clientCertAuth = true;
      trustedCaFile = caPath;
      certFile = certPath;
      keyFile = keyPath;
      peerCertFile = certPath;
      peerKeyFile = keyPath;
      peerTrustedCaFile = caPath;
      peerClientCertAuth = true;

      openFirewall = true;
    };

    # Bind only on the nebula address, so the public NIC never exposes etcd.
    # Wait for nebula to bring that address up before etcd binds.
    systemd.services.etcd = {
      after = [ "nebula-cluster.service" "sops-install-secrets.service" ];
      wants = [ "nebula-cluster.service" "sops-install-secrets.service" ];
      preStart = ''
        install -d -m 0700 -o etcd -g etcd ${lib.escapeShellArg cfg.dataDir}
      '';
      serviceConfig = {
        MemoryHigh = "192M";
        MemoryMax = "256M";
      };
    };
  };
}
