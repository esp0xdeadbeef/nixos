# External etcd members, parameterized per cluster.
#
# A cluster is a set of named members with their own addresses, client/peer
# ports, initial-cluster token, data directory and SOPS document/secret names.
# One host may run more than one member (for example the always-on edge host
# carries the third member of more than one failure domain), so each instance
# selects its own service name and data directory.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.etcd;

  instanceModule = { name, config, ... }:
    let
      safeName = lib.replaceStrings [ "-" ] [ "_" ] config.memberName;
    in
    {
      options = {
        enable = lib.mkEnableOption "this member of an external etcd cluster";

        serviceName = lib.mkOption {
          type = lib.types.str;
          default = "etcd";
          description = "systemd service name; use a distinct name when a host runs multiple members.";
        };

        memberName = lib.mkOption {
          type = lib.types.str;
          default = name;
          description = "etcd member name; must match the name in initialCluster.";
        };

        ip = lib.mkOption {
          type = lib.types.str;
          description = "Mesh IPv4 address this member binds and advertises.";
        };

        clientPort = lib.mkOption {
          type = lib.types.port;
          default = 2379;
          description = "etcd client API port.";
        };

        peerPort = lib.mkOption {
          type = lib.types.port;
          default = 2380;
          description = "etcd peer port.";
        };

        dataDir = lib.mkOption {
          type = lib.types.str;
          description = "Persistent etcd data directory.";
        };

        initialClusterToken = lib.mkOption {
          type = lib.types.str;
          description = "Initial cluster token; distinct per trust zone.";
        };

        sopsFile = lib.mkOption {
          type = lib.types.path;
          description = "SOPS document holding this cluster's CA and member certificates.";
        };

        secretPrefix = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Prefix for the CA/member secret names in sopsFile.";
        };

        caSecretName = lib.mkOption {
          type = lib.types.str;
          default = "${config.secretPrefix}etcd_ca_crt";
          description = "sops.secrets attribute holding this cluster's CA certificate.";
        };

        certSecretName = lib.mkOption {
          type = lib.types.str;
          default = "${config.secretPrefix}etcd_${safeName}_crt";
          description = "sops.secrets attribute holding this member's client/peer certificate.";
        };

        keySecretName = lib.mkOption {
          type = lib.types.str;
          default = "${config.secretPrefix}etcd_${safeName}_key";
          description = "sops.secrets attribute holding this member's client/peer key.";
        };

        members = lib.mkOption {
          type = lib.types.listOf (lib.types.submodule {
            options = {
              name = lib.mkOption { type = lib.types.str; };
              ip = lib.mkOption { type = lib.types.str; };
              clientPort = lib.mkOption { type = lib.types.port; default = 2379; };
              peerPort = lib.mkOption { type = lib.types.port; default = 2380; };
            };
          });
          default = [ ];
          description = "All members of this etcd cluster.";
        };

        nebulaService = lib.mkOption {
          type = lib.types.str;
          default = "nebula-cluster.service";
          description = "Nebula overlay service that must be up before etcd binds.";
        };
      };
    };

  enabled = lib.filterAttrs (_: inst: inst.enable) cfg;

  perInstance = lib.mapAttrsToList
    (name: inst:
      let
        caSecretName = inst.caSecretName;
        certSecretName = inst.certSecretName;
        keySecretName = inst.keySecretName;
        serviceName = inst.serviceName;
        caPath = config.sops.secrets.${caSecretName}.path;
        certPath = config.sops.secrets.${certSecretName}.path;
        keyPath = config.sops.secrets.${keySecretName}.path;
        initialCluster = map
          (member: "${member.name}=https://${member.ip}:${toString member.peerPort}")
          inst.members;
        etcdFlags = [
          "--name=${inst.memberName}"
          "--data-dir=${inst.dataDir}"
          "--listen-client-urls=https://${inst.ip}:${toString inst.clientPort}"
          "--advertise-client-urls=https://${inst.ip}:${toString inst.clientPort}"
          "--listen-peer-urls=https://${inst.ip}:${toString inst.peerPort}"
          "--initial-advertise-peer-urls=https://${inst.ip}:${toString inst.peerPort}"
          "--initial-cluster=${lib.concatStringsSep "," initialCluster}"
          "--initial-cluster-state=new"
          "--initial-cluster-token=${inst.initialClusterToken}"
          "--client-cert-auth=true"
          "--trusted-ca-file=${caPath}"
          "--cert-file=${certPath}"
          "--key-file=${keyPath}"
          "--peer-cert-file=${certPath}"
          "--peer-key-file=${keyPath}"
          "--peer-trusted-ca-file=${caPath}"
          "--peer-client-cert-auth=true"
        ];
      in
      {
        inherit name inst serviceName caSecretName certSecretName keySecretName caPath certPath keyPath initialCluster etcdFlags;
      })
    enabled;
in
{
  options.local.etcd = lib.mkOption {
    type = lib.types.attrsOf (lib.types.submodule instanceModule);
    default = { };
    description = "Per-instance external etcd member definitions.";
  };

  config = lib.mkIf (enabled != { }) {
    assertions = lib.flatten (map
      (entry: [
        {
          assertion = entry.inst.memberName != "" && entry.inst.ip != "" && entry.inst.dataDir != "" && entry.inst.members != [ ];
          message = "local.etcd.${entry.name}: memberName, ip, dataDir and members must be set.";
        }
        {
          assertion = lib.any
            (member: member.name == entry.inst.memberName && member.ip == entry.inst.ip
              && member.clientPort == entry.inst.clientPort && member.peerPort == entry.inst.peerPort)
            entry.inst.members;
          message = "local.etcd.${entry.name}: this member must be listed in members with matching ports.";
        }
        {
          assertion = lib.length entry.inst.members == 3;
          message = "local.etcd.${entry.name}: expected a three-member cluster.";
        }
      ])
      perInstance);

    sops.secrets = lib.listToAttrs (lib.flatten (map
      (entry:
        let
          mkSecret = attr: {
            name = attr;
            value = {
              sopsFile = entry.inst.sopsFile;
              owner = "root";
              group = "etcd";
              mode = "0440";
              restartUnits = [ "${entry.serviceName}.service" ]
                ++ lib.optional (config.services ? k3s && config.services.k3s.enable) "k3s.service";
            };
          };
        in
        [
          (mkSecret entry.caSecretName)
          (mkSecret entry.certSecretName)
          (mkSecret entry.keySecretName)
        ])
      perInstance));

    users.users.etcd = {
      isSystemUser = true;
      group = "etcd";
    };
    users.groups.etcd = { };

    systemd.tmpfiles.rules = map
      (entry: "d ${entry.inst.dataDir} 0700 etcd etcd -")
      perInstance;

    networking.firewall.allowedTCPPorts = lib.unique (lib.flatten (map
      (entry: [ entry.inst.clientPort entry.inst.peerPort ])
      perInstance));

    services.etcd = lib.mkMerge (map
      (entry: lib.mkIf (entry.serviceName == "etcd") {
        enable = true;
        name = entry.inst.memberName;
        dataDir = entry.inst.dataDir;
        listenClientUrls = [ "https://${entry.inst.ip}:${toString entry.inst.clientPort}" ];
        advertiseClientUrls = [ "https://${entry.inst.ip}:${toString entry.inst.clientPort}" ];
        listenPeerUrls = [ "https://${entry.inst.ip}:${toString entry.inst.peerPort}" ];
        initialAdvertisePeerUrls = [ "https://${entry.inst.ip}:${toString entry.inst.peerPort}" ];
        initialCluster = entry.initialCluster;
        initialClusterState = "new";
        initialClusterToken = entry.inst.initialClusterToken;
        clientCertAuth = true;
        trustedCaFile = entry.caPath;
        certFile = entry.certPath;
        keyFile = entry.keyPath;
        peerCertFile = entry.certPath;
        peerKeyFile = entry.keyPath;
        peerTrustedCaFile = entry.caPath;
        peerClientCertAuth = true;
      })
      perInstance);

    systemd.services = lib.listToAttrs (map
      (entry: {
        name = entry.serviceName;
        value = {
          description = lib.mkDefault "etcd member ${entry.inst.memberName}";
          after = [ "network-online.target" entry.inst.nebulaService "sops-install-secrets.service" ];
          wants = [ "network-online.target" entry.inst.nebulaService "sops-install-secrets.service" ];
          wantedBy = [ "multi-user.target" ];
          preStart = ''
            install -d -m 0700 -o etcd -g etcd ${lib.escapeShellArg entry.inst.dataDir}
          '';
          serviceConfig = {
            MemoryHigh = "192M";
            MemoryMax = "256M";
          } // lib.optionalAttrs (entry.serviceName != "etcd") {
            Type = "notify";
            User = "etcd";
            Group = "etcd";
            Restart = "on-failure";
            ExecStart = lib.escapeShellArgs ([ "${pkgs.etcd}/bin/etcd" ] ++ entry.etcdFlags);
          };
        };
      })
      perInstance);
  };
}
