{ config
, lib
, pkgs
, ...
}:
let
  caSecret = "nebula-ca-crt";
  certSecret = "nebula-host-crt";
  keySecret = "nebula-host-key";
  publicIpSecret = "nebula-lighthouse-public-ip";
  lighthouseAddress = "100.64.0.1";
  cobaltLighthouseAddress = "100.64.0.2";
  gammaLighthouseAddress = "100.64.0.15";
  deltaLighthouseAddress = "100.64.0.20";
  meshLighthouseSopsFile = ../../../secrets/nebula-mesh.yaml;
  sharedEndpoints = {
    neon = "nebula-neon-lighthouse-public-ip";
    cobalt = "nebula-cobalt-lighthouse-public-ip";
    gamma = "nebula-s-gamma-lighthouse-public-ip";
    delta = "nebula-s-delta-lighthouse-public-ip";
  };
  meshLighthouseAddresses = [
    lighthouseAddress
    cobaltLighthouseAddress
    gammaLighthouseAddress
    deltaLighthouseAddress
  ];
  cfg = config.local.network.nebula-mesh;
  renderedConfig = "nebula-mesh.json";
  serviceName = "nebula-mesh";
  restartUnits = [ "${serviceName}.service" ];
  overlayCheck = pkgs.writeShellApplication {
    name = "nebula-overlay-check";
    runtimeInputs = [ pkgs.python3 pkgs.iputils pkgs.curl ];
    text = ''
      exec python3 ${../../../nixos/server/nebula-overlay-check.py} "$@"
    '';
  };
  # Temporary while clients are being onboarded and mesh paths are tested.
  firewallRules = [
    {
      host = "any";
      port = "any";
      proto = "any";
    }
  ];
in
{
  options.local.network.nebula-mesh = {
    isLighthouse = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Act as a nebula.mesh lighthouse/relay on the fixed public endpoint.";
    };
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 0;
      description = "Fixed UDP listen port for a nebula.mesh lighthouse; 0 keeps the member default.";
    };
  };

  config = {
    environment.systemPackages = [ pkgs.nebula overlayCheck ];

    networking.firewall.allowedUDPPorts = lib.mkIf (cfg.listenPort != 0) [ cfg.listenPort ];

    sops.secrets = {
      ${caSecret} = {
        owner = "nebula-mesh";
        group = "nebula-mesh";
        mode = "0440";
        inherit restartUnits;
      };
      ${certSecret} = {
        owner = "nebula-mesh";
        group = "nebula-mesh";
        mode = "0440";
        inherit restartUnits;
      };
      ${keySecret} = {
        owner = "nebula-mesh";
        group = "nebula-mesh";
        mode = "0440";
        inherit restartUnits;
      };
      ${publicIpSecret}.restartUnits = restartUnits;
      ${sharedEndpoints.neon} = {
        sopsFile = meshLighthouseSopsFile;
        restartUnits = restartUnits;
      };
      ${sharedEndpoints.cobalt} = {
        sopsFile = meshLighthouseSopsFile;
        restartUnits = restartUnits;
      };
      ${sharedEndpoints.gamma} = {
        sopsFile = meshLighthouseSopsFile;
        restartUnits = restartUnits;
      };
      ${sharedEndpoints.delta} = {
        sopsFile = meshLighthouseSopsFile;
        restartUnits = restartUnits;
      };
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
            "192.168.3.10:4242"
            "${config.sops.placeholder.${sharedEndpoints.neon}}:4242"
          ];
          ${cobaltLighthouseAddress} = [
            "10.2.20.2:4242"
            "${config.sops.placeholder.${sharedEndpoints.cobalt}}:4255"
          ];
          ${gammaLighthouseAddress} = [
            "${config.sops.placeholder.${sharedEndpoints.gamma}}:4255"
          ];
          ${deltaLighthouseAddress} = [
            "${config.sops.placeholder.${sharedEndpoints.delta}}:4255"
          ];
        };
        lighthouse = {
          am_lighthouse = cfg.isLighthouse;
          hosts = lib.optionals (!cfg.isLighthouse) meshLighthouseAddresses;
          # Do not advertise virtual/container interfaces as underlay endpoints.
          # On k3s nodes flannel.1 and cni0 live in the pod network; a peer that
          # tried to reach those as an underlay address would route the Nebula
          # handshake through the very VXLAN tunnel it is trying to establish.
          # Every interface rule is deny, so unmatched physical/VLAN interfaces
          # remain advertised.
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
          # Never treat the k3s pod network as an underlay endpoint either, even
          # if a peer has a stale advertised address from before this filter.
          remote_allow_list = {
            "10.42.0.0/16" = false;
          };
        };
        relay = {
          am_relay = cfg.isLighthouse;
          relays = lib.optionals (!cfg.isLighthouse) meshLighthouseAddresses;
          use_relays = true;
        };
        listen = {
          host = "[::]";
          port = cfg.listenPort;
        };
        tun = {
          disabled = false;
          dev = "nebula.mesh";
        };
        firewall = {
          inbound = firewallRules;
          outbound = firewallRules;
        };
      };
      owner = "nebula-mesh";
      group = "nebula-mesh";
      mode = "0440";
    };

    users = {
      groups.${serviceName} = { };
      users.${serviceName} = {
        description = "Nebula mesh service user";
        group = serviceName;
        isSystemUser = true;
      };
    };

    systemd.services.${serviceName} = {
      description = "Nebula VPN service for mesh";
      wantedBy = [ "multi-user.target" ];
      wants = [ "basic.target" ];
      after = [
        "basic.target"
        "network.target"
      ];
      before = [ "sshd.service" ];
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
