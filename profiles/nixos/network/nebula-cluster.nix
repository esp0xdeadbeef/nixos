# Parameterized per-environment Nebula k3s trust-zone overlay.
#
# One module, one service/interface per configured environment. The CA, host
# certificate/key, lighthouse endpoint, subnet, lighthouse address and tun
# device all come from `profiles.nixos.network.nebula-clusters`; the host
# supplies only its own SOPS document. Each environment is an independent
# Nebula network with its own CA, so a node in one trust zone cannot reach
# another zone's etcd/k3s API without an explicit certificate in that zone.
{ config
, lib
, pkgs
, profiles
, ...
}:
let
  cfg = config.local.network.nebula-clusters;
  clusters = profiles.nixos.network.nebula-clusters;
  enabled = lib.filterAttrs (_: instance: instance.enable) cfg;
  firewallRules = [
    {
      host = "any";
      port = "any";
      proto = "any";
    }
  ];

  perInstance = lib.mapAttrsToList
    (name: instance:
      let
        cluster = clusters.${name};
        prefix = cluster.secretPrefix;
        caSecret = "${prefix}-ca-crt";
        certSecret = "${prefix}-host-crt";
        keySecret = "${prefix}-host-key";
        endpointSecret = "${prefix}-lighthouse-endpoint";
        renderedConfig = "nebula-${name}.json";
        serviceName = "nebula-${name}";
        restartUnits = [ "${serviceName}.service" ];
      in
      {
        inherit name instance cluster prefix caSecret certSecret keySecret endpointSecret renderedConfig serviceName restartUnits;
      })
    enabled;

  instanceModule = { name, ... }:
    {
      options = {
        enable = lib.mkEnableOption "the ${name} k3s cluster Nebula overlay";
        isLighthouse = lib.mkEnableOption "acting as the ${name} overlay lighthouse/relay";

        sopsFile = lib.mkOption {
          type = lib.types.nullOr lib.types.path;
          default = null;
          description = "SOPS document holding this host's ${name} overlay CA, certificate, key and lighthouse endpoint.";
        };

        listenPort = lib.mkOption {
          type = lib.types.port;
          default = clusters.${name}.lighthousePort;
          description = "UDP listen port for this host on the ${name} overlay; distinct per host behind shared NAT.";
        };
      };
    };
in
{
  options.local.network.nebula-clusters = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule instanceModule);
    default = { };
    description = "Per-environment k3s Nebula overlays enabled on this host.";
  };

  config = lib.mkIf (enabled != { }) {
    environment.systemPackages = [ pkgs.nebula ];
    networking.firewall.allowedUDPPorts = map (entry: entry.instance.listenPort) perInstance;

    sops.secrets = lib.listToAttrs (lib.flatten (map
      (entry:
        let
          inherit (entry) instance caSecret certSecret keySecret endpointSecret serviceName restartUnits;
          mk = name: value: { inherit name value; };
        in
        [
          (mk caSecret {
            inherit (instance) sopsFile;
            owner = serviceName;
            group = serviceName;
            mode = "0440";
            inherit restartUnits;
          })
          (mk certSecret {
            inherit (instance) sopsFile;
            owner = serviceName;
            group = serviceName;
            mode = "0440";
            inherit restartUnits;
          })
          (mk keySecret {
            inherit (instance) sopsFile;
            owner = serviceName;
            group = serviceName;
            mode = "0440";
            inherit restartUnits;
          })
          (mk endpointSecret {
            inherit (instance) sopsFile;
            inherit restartUnits;
          })
        ])
      perInstance));

    sops.templates = lib.listToAttrs (map
      (entry:
        let
          inherit (entry) name instance cluster caSecret certSecret keySecret endpointSecret renderedConfig serviceName;
        in
        lib.nameValuePair renderedConfig {
          content = builtins.toJSON {
            pki = {
              ca = config.sops.secrets.${caSecret}.path;
              cert = config.sops.secrets.${certSecret}.path;
              key = config.sops.secrets.${keySecret}.path;
            };
            static_host_map = lib.optionalAttrs (!instance.isLighthouse) {
              ${cluster.lighthouseAddress} = [
                "${config.sops.placeholder.${endpointSecret}}"
              ];
            };
            lighthouse = {
              am_lighthouse = instance.isLighthouse;
              hosts = lib.optional (!instance.isLighthouse) cluster.lighthouseAddress;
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
              am_relay = instance.isLighthouse;
              relays = [ cluster.lighthouseAddress ];
              use_relays = true;
            };
            listen = {
              host = "[::]";
              port = instance.listenPort;
            };
            tun = {
              disabled = false;
              dev = cluster.tunDevice;
            };
            firewall = {
              inbound = firewallRules;
              outbound = firewallRules;
            };
          };
          owner = serviceName;
          group = serviceName;
          mode = "0440";
        })
      perInstance);

    users = {
      groups = lib.listToAttrs (map (entry: lib.nameValuePair entry.serviceName { }) perInstance);
      users = lib.listToAttrs (map
        (entry: lib.nameValuePair entry.serviceName {
          description = "Dedicated Nebula ${entry.name} cluster overlay service user";
          group = entry.serviceName;
          isSystemUser = true;
        })
        perInstance);
    };

    systemd.services = lib.listToAttrs (map
      (entry:
        let
          inherit (entry) name instance renderedConfig serviceName;
        in
        lib.nameValuePair serviceName {
          description = "Dedicated Nebula overlay for the ${name} k3s cluster";
          wantedBy = [ "multi-user.target" ];
          wants = [ "basic.target" ];
          after = [ "basic.target" "network.target" ];
          before = [ "sshd.service" "etcd.service" "k3s.service" "k3s-agent.service" ];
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
        })
      perInstance);

    assertions = lib.flatten (map
      (entry: [
        {
          assertion = clusters ? ${entry.name};
          message = "local.network.nebula-clusters.${entry.name}: unknown environment; expected one of ${builtins.concatStringsSep ", " (builtins.attrNames clusters)}.";
        }
        {
          assertion = entry.instance.sopsFile != null;
          message = "local.network.nebula-clusters.${entry.name}: enable requires sopsFile.";
        }
      ])
      perInstance);
  };
}
