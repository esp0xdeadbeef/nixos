{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.network.nebula-cluster;
  caSecret = "nebula-cluster-ca-crt";
  certSecret = "nebula-cluster-host-crt";
  keySecret = "nebula-cluster-host-key";
  endpointSecret = "nebula-cluster-lighthouse-endpoint";
  lighthouseAddress = "100.66.0.20";
  renderedConfig = "nebula-cluster.json";
  serviceName = "nebula-cluster";
  restartUnits = [ "${serviceName}.service" ];
  firewallRules = [
    {
      host = "any";
      port = "any";
      proto = "any";
    }
  ];
in
{
  options.local.network.nebula-cluster = {
    enable = lib.mkEnableOption "dedicated Nebula overlay for the s-delta/k3s mesh" // {
      default = true;
    };
    isLighthouse = lib.mkEnableOption "act as the dedicated lighthouse/relay on s-delta";
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 4242;
      description = "UDP listen port for the cluster overlay (distinct per host behind shared NAT).";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ pkgs.nebula ];
    networking.firewall.allowedUDPPorts = [ cfg.listenPort ];

    sops.secrets = {
      ${caSecret} = {
        owner = serviceName;
        group = serviceName;
        mode = "0440";
        inherit restartUnits;
      };
      ${certSecret} = {
        owner = serviceName;
        group = serviceName;
        mode = "0440";
        inherit restartUnits;
      };
      ${keySecret} = {
        owner = serviceName;
        group = serviceName;
        mode = "0440";
        inherit restartUnits;
      };
      ${endpointSecret}.restartUnits = restartUnits;
    };

    sops.templates.${renderedConfig} = {
      content = builtins.toJSON {
        pki = {
          ca = config.sops.secrets.${caSecret}.path;
          cert = config.sops.secrets.${certSecret}.path;
          key = config.sops.secrets.${keySecret}.path;
        };
        static_host_map = lib.optionalAttrs (!cfg.isLighthouse) {
          ${lighthouseAddress} = [
            "${config.sops.placeholder.${endpointSecret}}"
          ];
        };
        lighthouse = {
          am_lighthouse = cfg.isLighthouse;
          hosts = lib.optional (!cfg.isLighthouse) lighthouseAddress;
          local_allow_list.interfaces = {
            "lo" = false;
            "flannel.*" = false;
            "cni.*" = false;
            "veth.*" = false;
            "docker.*" = false;
            "br-.*" = false;
            "podman.*" = false;
            "virbr.*" = false;
            "lxcbr.*" = false;
            "nebula.*" = false;
          };
          remote_allow_list = {
            "10.42.0.0/16" = false;
          };
        };
        relay = {
          am_relay = cfg.isLighthouse;
          relays = [ lighthouseAddress ];
          use_relays = true;
        };
        listen = {
          host = "[::]";
          port = cfg.listenPort;
        };
        tun = {
          disabled = false;
          dev = "nebula.cluster";
        };
        firewall = {
          inbound = firewallRules;
          outbound = firewallRules;
        };
      };
      owner = serviceName;
      group = serviceName;
      mode = "0440";
    };

    users = {
      groups.${serviceName} = { };
      users.${serviceName} = {
        description = "Dedicated Nebula cluster overlay service user";
        group = serviceName;
        isSystemUser = true;
      };
    };

    systemd.services.${serviceName} = {
      description = "Dedicated Nebula overlay for s-delta and k3s nodes";
      wantedBy = [ "multi-user.target" ];
      wants = [ "basic.target" ];
      after = [ "basic.target" "network.target" ];
      before = [ "sshd.service" "etcd.service" "k3s.service" ];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "notify";
        Restart = "always";
        ExecStartPre = "${pkgs.nebula}/bin/nebula -test -config ${config.sops.templates.${renderedConfig}.path}";
        ExecStart = "${pkgs.nebula}/bin/nebula -config ${config.sops.templates.${renderedConfig}.path}";
        ExecReload = "${pkgs.coreutils}/bin/kill -s HUP $MAINPID";
        UMask = "0027";
        CapabilityBoundingSet = "CAP_NET_ADMIN";
        AmbientCapabilities = "CAP_NET_ADMIN";
        LockPersonality = true;
        NoNewPrivileges = true;
        PrivateDevices = false;
        DeviceAllow = "/dev/net/tun rw";
        DevicePolicy = "closed";
        PrivateTmp = true;
        PrivateUsers = false;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = true;
        RestrictNamespaces = true;
        RestrictSUIDSGID = true;
        User = serviceName;
        Group = serviceName;
      };
    };
  };
}
