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
        runtime = instance.runtimeFiles.enable;
        caPath = if runtime then "/run/${serviceName}/ca.crt" else config.sops.secrets.${caSecret}.path;
        certPath = if runtime then "/run/${serviceName}/host.crt" else config.sops.secrets.${certSecret}.path;
        keyPath = if runtime then "/run/${serviceName}/host.key" else config.sops.secrets.${keySecret}.path;
        configPath = if runtime then "/run/${serviceName}/config.json" else config.sops.templates.${renderedConfig}.path;
        endpointPlaceholder = if runtime then "__NEBULA_LIGHTHOUSE_ENDPOINT__" else config.sops.placeholder.${endpointSecret};
        renderedJson = builtins.toJSON {
          pki = {
            ca = caPath;
            cert = certPath;
            key = keyPath;
          };
          static_host_map = lib.optionalAttrs (!instance.isLighthouse) {
            ${cluster.lighthouseAddress} = [ endpointPlaceholder ];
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
        runtimeConfig = pkgs.writeShellApplication {
          name = "nebula-${name}-runtime-config";
          runtimeInputs = [ pkgs.coreutils pkgs.gnused ];
          text = ''
            set -euo pipefail
            for f in ${lib.escapeShellArg instance.runtimeFiles.caFile} ${lib.escapeShellArg instance.runtimeFiles.certFile} ${lib.escapeShellArg instance.runtimeFiles.keyFile} ${lib.escapeShellArg instance.runtimeFiles.endpointFile}; do
              if [ ! -r "$f" ] || [ ! -s "$f" ]; then
                echo "nebula-${name}: missing or empty runtime credential: $f" >&2
                exit 1
              fi
            done
            endpoint=$(tr -d '\r\n' < ${lib.escapeShellArg instance.runtimeFiles.endpointFile})
            case "$endpoint" in
              "" | *[!0-9A-Za-z.:_-]*)
                echo "nebula-${name}: invalid lighthouse endpoint in ${instance.runtimeFiles.endpointFile}" >&2
                exit 1
                ;;
            esac
            install -d -m 0750 -o root -g ${serviceName} /run/${serviceName}
            if [ -c /dev/net/tun ]; then chmod 0666 /dev/net/tun; fi
            install -m 0440 -o root -g ${serviceName} ${lib.escapeShellArg instance.runtimeFiles.caFile} /run/${serviceName}/ca.crt
            install -m 0440 -o root -g ${serviceName} ${lib.escapeShellArg instance.runtimeFiles.certFile} /run/${serviceName}/host.crt
            install -m 0440 -o root -g ${serviceName} ${lib.escapeShellArg instance.runtimeFiles.keyFile} /run/${serviceName}/host.key
            umask 027
            tmp=/run/${serviceName}/config.json.tmp
            printf '%s\n' ${lib.escapeShellArg renderedJson} | sed "s|__NEBULA_LIGHTHOUSE_ENDPOINT__|$endpoint|g" > "$tmp"
            chown root:${serviceName} "$tmp"
            chmod 0640 "$tmp"
            mv -f "$tmp" /run/${serviceName}/config.json
          '';
        };
      in
      {
        inherit name instance cluster prefix caSecret certSecret keySecret endpointSecret renderedConfig serviceName restartUnits runtime configPath renderedJson runtimeConfig;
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

        edgeEgress = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = "Route/SNAT this overlay's traffic to the public internet from the edge host; only preprod may opt in (URS-83 forbids prod egress).";
        };

        runtimeFiles = {
          enable = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = "Read overlay credentials from runtime files on the container share instead of SOPS declarations.";
          };
          caFile = lib.mkOption { type = lib.types.str; default = ""; };
          certFile = lib.mkOption { type = lib.types.str; default = ""; };
          keyFile = lib.mkOption { type = lib.types.str; default = ""; };
          endpointFile = lib.mkOption { type = lib.types.str; default = ""; };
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
      (lib.filter (entry: !entry.runtime) perInstance)));

    sops.templates = lib.listToAttrs (map
      (entry:
        lib.nameValuePair entry.renderedConfig {
          content = entry.renderedJson;
          owner = entry.serviceName;
          group = entry.serviceName;
          mode = "0440";
        })
      (lib.filter (entry: !entry.runtime) perInstance));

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
          inherit (entry) name instance serviceName runtime configPath runtimeConfig;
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
            ExecStartPre =
              lib.optional runtime "+${lib.getExe runtimeConfig}"
              ++ [ "${pkgs.nebula}/bin/nebula -test -config ${configPath}" ];
            ExecStart = "${pkgs.nebula}/bin/nebula -config ${configPath}";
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
          assertion = entry.instance.runtimeFiles.enable || entry.instance.sopsFile != null;
          message = "local.network.nebula-clusters.${entry.name}: enable requires sopsFile or runtimeFiles.enable.";
        }
        {
          assertion = !entry.instance.runtimeFiles.enable || (entry.instance.runtimeFiles.caFile != "" && entry.instance.runtimeFiles.certFile != "" && entry.instance.runtimeFiles.keyFile != "" && entry.instance.runtimeFiles.endpointFile != "");
          message = "local.network.nebula-clusters.${entry.name}: runtimeFiles.enable requires caFile, certFile, keyFile and endpointFile.";
        }
        {
          assertion = !(entry.instance.edgeEgress && entry.name == "prod");
          message = "local.network.nebula-clusters.${entry.name}: edgeEgress is forbidden for prod (URS-83 / prodOffline); prod must have no internet egress.";
        }
      ])
      perInstance);
  };
}
