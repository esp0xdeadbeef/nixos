{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.network.nebula-mesh-lighthouse;
  caSecret = "nebula-ca-crt";
  certSecret = "nebula-lighthouse-crt";
  keySecret = "nebula-lighthouse-key";
  renderedConfig = "nebula-mesh-lighthouse.json";
  serviceName = "nebula-mesh-lighthouse";
  restartUnits = [ "${serviceName}.service" ];
  warning = "nebula-mesh-lighthouse: temporary split lighthouse/member workaround; this must eventually be changed once Nebula supports lighthouse nodes that also use the mesh, or the old overlay is retired";
  firewallRules = [
    {
      host = "any";
      port = "any";
      proto = "any";
    }
  ];
in
{
  imports = [ ./nebula-mesh.nix ];

  options.local.network.nebula-mesh-lighthouse = {
    enable = lib.mkEnableOption "dedicated nebula.mesh lighthouse process alongside the host mesh member" // {
      default = true;
    };
    listenPort = lib.mkOption {
      type = lib.types.port;
      default = 4242;
      description = "UDP listen port for the dedicated mesh lighthouse/relay.";
    };
  };

  config = lib.mkIf cfg.enable (
    builtins.trace warning {
      networking.firewall.allowedUDPPorts = [ cfg.listenPort ];

      sops.secrets = {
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
      };

      sops.templates.${renderedConfig} = {
        content = builtins.toJSON {
          pki = {
            ca = config.sops.secrets.${caSecret}.path;
            cert = config.sops.secrets.${certSecret}.path;
            key = config.sops.secrets.${keySecret}.path;
          };
          lighthouse = {
            am_lighthouse = true;
            hosts = [ ];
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
            am_relay = true;
            relays = [ ];
            use_relays = true;
          };
          listen = {
            host = "[::]";
            port = cfg.listenPort;
          };
          tun = {
            disabled = true;
            dev = "nebula.mesh-lighthouse";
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

      systemd.services.${serviceName} = {
        description = "Dedicated Nebula mesh lighthouse/relay";
        wantedBy = [ "multi-user.target" ];
        wants = [ "basic.target" ];
        after = [
          "basic.target"
          "network.target"
        ];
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
          PrivateTmp = true;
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
          User = "nebula-mesh";
          Group = "nebula-mesh";
        };
      };
    }
  );
}
