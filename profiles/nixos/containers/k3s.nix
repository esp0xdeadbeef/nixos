# k3s, as a role rather than a host.
#
# The control-plane VMs and the ingress-only s-delta agent all use this
# profile; the only differences are the role and where the join token comes
# from, so the shape lives here and each host supplies its identity. Keeping it
# a profile means a node is a copy of a `default.nix`, not a copy of the k3s
# wiring.
#
# servicelb is disabled deliberately: a LoadBalancer implementation that says
# "yes" while nothing routes to it is worse than one that says "no". Traefik is
# kept -- it is k3s's own ingress, maintained with k3s, and it is the thing the
# public L4 forwarder in front of this node dials.
{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  cfg = config.local.k3s;
  cluster = profiles.nixos.containers.k3s-clusters.${cfg.etcdCluster};
  etcdCfg = config.local.etcd.${cfg.etcdCluster};
  etcdEndpoint = member: "https://${member.ip}:${toString member.clientPort}";
  etcdOwnMember = lib.findFirst (member: member.name == etcdCfg.memberName)
    (throw "local.k3s: etcd member ${etcdCfg.memberName} is not in cluster ${cfg.etcdCluster}")
    etcdCfg.members;
  etcdDatastoreMember = lib.findFirst (member: member.name == cluster.datastoreMember)
    (throw "local.k3s: datastore member ${cluster.datastoreMember} is not in cluster ${cfg.etcdCluster}")
    etcdCfg.members;
  etcdEndpoints = lib.unique [
    (etcdEndpoint etcdOwnMember)
    (etcdEndpoint etcdDatastoreMember)
  ];

  serverTokenPath =
    if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.tokenFile
    else config.sops.secrets."k3s-cluster-token".path;
  agentTokenPath =
    if cfg.tokenFile != null then toString cfg.tokenFile
    else if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.tokenFile
    else "";
  encryptionConfigPath =
    if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.encryptionConfigFile
    else config.sops.templates."k3s-encryption-config".path;
  etcdSecretPaths = lib.optionals
    (cfg.role == "server" && cfg.datastore == "external-etcd" && !cfg.runtimeSecrets.enable)
    [
      config.sops.secrets.${etcdCfg.caSecretName}.path
      config.sops.secrets.${etcdCfg.certSecretName}.path
      config.sops.secrets.${etcdCfg.keySecretName}.path
    ];
  preflightSecretFiles = lib.unique (
    lib.optional (cfg.role == "server") serverTokenPath
    ++ lib.optional (cfg.role == "server") encryptionConfigPath
    ++ lib.optional (cfg.role == "agent") agentTokenPath
    ++ etcdSecretPaths
    ++ lib.optional cfg.runtimeSecrets.enable cfg.runtimeSecrets.caFile
  );

  # containerd's image/snapshot store is reproducible, so it lives on the local
  # /persist-state btrfs disk where overlayfs works and snapshots are cheap.
  # /var/lib/rancher (TLS material, rendered manifests, etcd snapshots) stays on
  # the backed-up virtiofs /persist share. External etcd data and the Longhorn
  # replica image live on /persist-state as well.
  containerdStateDir = "${cfg.stateRoot}/k3s/containerd";
  containerdMountPoint = "/var/lib/rancher/k3s/agent/containerd";
  rancherEtcStateDir = "${cfg.stateRoot}/k3s/etc-rancher";
  prepareK3sState = ''
    set -euo pipefail
    install -d -m 0700 ${containerdStateDir} ${containerdMountPoint}
    if ! ${pkgs.util-linux}/bin/mountpoint -q ${containerdMountPoint}; then
      ${pkgs.util-linux}/bin/mount --bind ${containerdStateDir} ${containerdMountPoint}
    fi
    # /etc/rancher/node/password is the agent's node credential; the VM root
    # is rebuilt on every image update, so keep it on the local state disk or
    # the agent registers with a new password and the server rejects it.
    install -d -m 0700 ${rancherEtcStateDir}/node /etc/rancher
    if [ ! -s ${rancherEtcStateDir}/node/password ] && [ -s /etc/rancher/node/password ] && [ ! -L /etc/rancher ]; then
      install -m 0600 /etc/rancher/node/password ${rancherEtcStateDir}/node/password
    fi
    if ! ${pkgs.util-linux}/bin/mountpoint -q /etc/rancher; then
      ${pkgs.util-linux}/bin/mount --bind ${rancherEtcStateDir} /etc/rancher
    fi
    if [ -n ${lib.escapeShellArg registryMirrorsYaml} ]; then
      install -d -m 0755 /etc/rancher/k3s
      printf 'mirrors:\n%s\n' ${lib.escapeShellArg registryMirrorsYaml} > /etc/rancher/k3s/registries.yaml
    else
      # /etc/rancher is persisted under /persist-state; remove stale manual
      # mirror entries when no mirrors are configured.
      rm -f /etc/rancher/k3s/registries.yaml
    fi
    ${lib.optionalString (cfg.role == "server") ''
      enc_src=${if cfg.runtimeSecrets.enable then lib.escapeShellArg cfg.runtimeSecrets.encryptionConfigFile else config.sops.templates."k3s-encryption-config".path}
      if [ -s "$enc_src" ]; then
        install -d -m 0700 /var/lib/rancher/k3s/server/cred
        install -m 0600 "$enc_src" /var/lib/rancher/k3s/server/cred/encryption-config.json
      fi
      # The built-in coredns addon is disabled in favour of coredns-ha; remove
      # the stale addon manifest from the persisted directory so it cannot be
      # re-applied with its single replica.
      rm -f /var/lib/rancher/k3s/server/manifests/coredns.yaml
    ''}
  '';

  # Longhorn's host-namespace helper commands are invoked by bare name through
  # nsenter, so they must be reachable on the standard PATH (/usr/bin, /usr/sbin)
  # as well as /run/current-system/sw/bin. NixOS only populates the latter.
  longhornHostBins = [
    "blkid"
    "cryptsetup"
    "dmsetup"
    "e2fsck"
    "fstrim"
    "iscsiadm"
    "lsblk"
    "mkfs.ext4"
    "mkfs.xfs"
    "modprobe"
    "mount.nfs"
    "resize2fs"
    "xfs_repair"
  ];
  longhornCompatRules =
    lib.concatMap
      (
        dir:
        map (name: "L+ ${dir}/${name} - - - - /run/current-system/sw/bin/${name}") longhornHostBins
        ++ [
          "L+ ${dir}/mount - - - - /run/wrappers/bin/mount"
          "L+ ${dir}/umount - - - - /run/wrappers/bin/umount"
        ]
      )
      [ "/usr/bin" "/usr/sbin" ];
  registryMirrorsYaml = lib.concatStringsSep "\n" (
    lib.mapAttrsToList
      (
        host: endpoint:
          "  ${host}:\n    endpoint:\n      - ${endpoint}"
      )
      cfg.registryMirrors
  );
in
{
  imports = [ ./etcd.nix ./coredns.nix ];

  options.local.k3s = {
    enable = lib.mkEnableOption "k3s on this host";

    role = lib.mkOption {
      type = lib.types.enum [ "server" "agent" ];
      default = "agent";
      description = ''
        `server` is a k3s control-plane node. Both cluster servers use the
        external three-member etcd cluster (one member per failure domain:
        s-delta and the two k3s VMs), so either VM can be lost without losing
        quorum.
      '';
    };

    serverAddr = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "https://100.64.0.17:6443";
      description = "Server URL for an agent. Must be the nebula address: the API is not exposed publicly.";
    };

    tokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "Path to the join token (a sops secret on agents; generated by the server on itself).";
    };

    stateRoot = lib.mkOption {
      type = lib.types.str;
      default = "/persist-state";
      description = ''
        Persistent state root for k3s agent containerd and node credentials.
        The control-plane VMs use their local state disk; s-delta uses
        /persist because its root filesystem is tmpfs.
      '';
    };

    persistRoot = lib.mkOption {
      type = lib.types.str;
      default = "/persist";
      description = ''
        Persistent root backing /var/lib/rancher (TLS material, rendered
        manifests, agent state). Containers without /persist keep this under
        their local state directory.
      '';
    };

    ingress = {
      enable = lib.mkEnableOption ''
        the cluster ingress on the node's :80/:443

        On the server only: Traefik runs as a DaemonSet with hostPort 80/443 (see
        the HelmChartConfig below), so the address the public forwarder dials is
        the node's mesh address and nothing has to be port-forwarded inside the
        cluster.
      '';
    };

    tlsSans = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "100.64.0.17" "k3s.internal" ];
      description = "Extra SANs for the API certificate. The nebula address is what clients dial.";
    };

    datastore = lib.mkOption {
      type = lib.types.enum [ "external-etcd" "embedded" ];
      default = "external-etcd";
      description = "Use the shared external etcd datastore or the server's embedded SQLite datastore.";
    };

    etcdCluster = lib.mkOption {
      type = lib.types.str;
      default = "shared";
      example = "prod";
      description = "Key into profiles.nixos.containers.k3s-clusters selecting this cluster's etcd topology.";
    };

    nodeName = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "k3s node identity derived from the VM-instance/hostname inventory, never from SOPS values.";
    };

    nebulaService = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = cluster.nebulaService;
      description = "Overlay service k3s orders after; null for an embedded/isolated cluster with its own runtime overlay unit.";
    };

    runtimeSecrets = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Use runtime SOPS-materialized token/encryption/CA files instead of repo SOPS declarations; unreadable files fail closed before k3s starts.";
      };
      tokenFile = lib.mkOption { type = lib.types.str; default = "/run/secrets/k3s-token"; };
      encryptionConfigFile = lib.mkOption { type = lib.types.str; default = "/run/secrets/k3s-encryption-config.json"; };
      caFile = lib.mkOption { type = lib.types.str; default = "/run/secrets/k3s-ca.crt"; };
    };

    preflight = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Verify every required join-key/CA/encryption/etcd secret is readable and non-empty before k3s starts.";
      };
    };

    fence = {
      enable = lib.mkOption { type = lib.types.bool; default = true; };
      intervalSeconds = lib.mkOption { type = lib.types.int; default = 10; };
      leasePrefix = lib.mkOption { type = lib.types.str; default = "autopersist-node-fence"; };
    };

    instanceIdFile = lib.mkOption {
      type = lib.types.str;
      default = "/persist/etc/k3s-instance-id";
      description = "Per-VM-instance identity used for node fencing; generated on first boot if absent.";
    };

    etcdSnapshot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.role == "server" && cfg.datastore == "external-etcd";
        description = "Run the daily etcdctl snapshot timer on this server.";
      };
      schedule = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 03:00:00";
        description = "systemd OnCalendar expression for the etcd snapshot timer.";
      };
      retainDays = lib.mkOption {
        type = lib.types.int;
        default = 14;
        description = "Delete etcd snapshot files older than this many days.";
      };
    };

    flannelInterface = lib.mkOption {
      type = lib.types.str;
      default = cluster.flannelInterface;
      description = "Underlay interface for flannel VXLAN traffic; pinned to this cluster's own overlay.";
    };

    storageNode = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Prepare Longhorn host prerequisites on this node (defaults to server nodes).";
    };

    tokenSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      description = "SOPS file containing the cluster token.";
    };

    tokenSecretKey = lib.mkOption {
      type = lib.types.str;
      default = "k3s/token";
      description = "Key of the cluster token in tokenSecretFile.";
    };

    encryptionConfigSecretFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      description = "SOPS file containing the k3s secrets encryption configuration.";
    };

    encryptionConfigSecretKey = lib.mkOption {
      type = lib.types.str;
      default = "k3s/encryption_config";
      description = "Key of the encryption configuration in encryptionConfigSecretFile.";
    };

    registryMirrors = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "registry.example.com" = "http://10.0.0.10:5000";
      };
      description = ''
        containerd registry mirrors for k3s nodes. Each key is an image
        registry hostname and the value is the endpoint containerd dials
        instead of leaving the cluster.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    local.k3s.storageNode = lib.mkDefault (cfg.role == "server");

    # Longhorn v1 data engine needs the host iSCSI initiator and a writable
    # ext4/XFS filesystem backing its replica store. The k3s VM's root is an
    # overlay and /persist-state is btrfs, so carve a small ext4 image there
    # and mount it at Longhorn's default data path before k3s starts. Only
    # control-plane servers store Longhorn replicas; an agent (the ingress-only
    # s-delta node) must not create or mount a replica store.
    boot.kernelModules = lib.optionals cfg.storageNode [ "iscsi_tcp" "dm_mod" "dm_crypt" "ext4" "xfs" ];
    services.openiscsi = {
      enable = cfg.storageNode;
      name = "iqn.2026-12.nl.autopersist:${config.networking.hostName}";
    };
    environment.systemPackages = lib.optionals cfg.storageNode [
      pkgs.openiscsi
      pkgs.util-linux
      pkgs.e2fsprogs
      pkgs.xfsprogs
      pkgs.nfs-utils
      pkgs.cryptsetup
      pkgs.lvm2
      pkgs.kmod
    ];
    systemd.services.longhorn-data = lib.mkIf cfg.storageNode {
      description = "Prepare the local Longhorn replica filesystem";
      wantedBy = [ "k3s.service" ];
      before = [ "k3s.service" ];
      unitConfig.RequiresMountsFor = "/persist-state";
      path = [
        pkgs.coreutils
        pkgs.util-linux
        pkgs.e2fsprogs
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        img=/persist-state/longhorn.img
        mnt=/var/lib/longhorn
        want=$((12 * 1024 * 1024 * 1024))
        if [ ! -f "$img" ]; then
          truncate -s 12G "$img"
          mkfs.ext4 -F -L longhorn "$img"
        fi
        mkdir -p "$mnt"
        if ! mountpoint -q "$mnt"; then
          mount -o loop "$img" "$mnt"
        fi
        if [ "$(stat -c %s "$img")" -lt "$want" ]; then
          truncate -s 12G "$img"
          dev=$(findmnt -no SOURCE "$mnt")
          losetup -c "$dev"
          resize2fs "$dev"
        fi
        mount --make-shared "$mnt"
        mount --make-shared /dev 2>/dev/null || true
      '';
    };

    # containerd refuses to create a pod sandbox without /etc/hosts ("failed to
    # generate sandbox hosts file"), and this guest profile does not get one:
    # every pod, including the ingress, then sits in ContainerCreating forever.
    # The nixos-shell-vm helper module disables this file, and containerd
    # cannot create a pod sandbox without it, so every pod (including the
    # ingress) sits in ContainerCreating. The force is deliberate.
    environment.etc.hosts.enable = lib.mkForce true;


    # An agent without a server to dial is a configuration error, not a default.
    assertions = [
      {
        assertion = cfg.role != "agent" || cfg.serverAddr != null;
        message = "local.k3s: role = \"agent\" needs serverAddr (the control plane's nebula address).";
      }
      {
        assertion = cfg.role != "agent" || cfg.tokenFile != null || (cfg.runtimeSecrets.enable && cfg.runtimeSecrets.tokenFile != "");
        message = "local.k3s: role = \"agent\" needs tokenFile (an agent-scoped sops token).";
      }
      {
        assertion = cfg.role != "server" || cfg.tlsSans != [ ];
        message = "local.k3s: a server needs tlsSans (its nebula address) for nodeIP and etcd.";
      }
      {
        assertion = cfg.flannelInterface == cluster.flannelInterface;
        message = "local.k3s: flannelInterface must be the ${cfg.etcdCluster} cluster overlay (${cluster.flannelInterface}).";
      }
      {
        assertion = !cfg.runtimeSecrets.enable || (cfg.runtimeSecrets.tokenFile != "" && cfg.runtimeSecrets.caFile != "" && (cfg.role != "server" || cfg.runtimeSecrets.encryptionConfigFile != ""));
        message = "local.k3s: runtimeSecrets.enable requires tokenFile and caFile paths (and encryptionConfigFile on a server).";
      }
    ];

    # The VM root is rebuilt from the image on every start, so k3s state has to
    # live on the persistent disk. It is bind-mounted rather than moved with
    # --data-dir: the NixOS module writes manifests to the fixed
    # /var/lib/rancher/k3s/server/manifests path, and a moved data-dir silently
    # orphans every declared manifest (no traefik, no ingresses, no pages).
    # One fixed cluster token, shared by both hosts, so an agent never has to be
    # re-synchronised when the control plane is rebuilt: a generated token
    # changes with every new data-dir and the agent then fails CA validation.
    sops.secrets = lib.optionalAttrs (cfg.role == "server" && !cfg.runtimeSecrets.enable) {
      "k3s-cluster-token" = {
        sopsFile = cfg.tokenSecretFile;
        key = cfg.tokenSecretKey;
        owner = "root";
        group = "root";
        mode = "0400";
        restartUnits = [ "k3s.service" ];
      };

      "k3s_encryption_config" = {
        sopsFile = cfg.encryptionConfigSecretFile;
        key = cfg.encryptionConfigSecretKey;
        owner = "root";
        group = "root";
        mode = "0400";
        restartUnits = [ "k3s.service" ];
      };
    };

    sops.templates = lib.optionalAttrs (cfg.role == "server" && !cfg.runtimeSecrets.enable) {
      "k3s-encryption-config" = {
        content = config.sops.placeholder."k3s_encryption_config";
        owner = "root";
        group = "root";
        mode = "0600";
      };
    };

    # The selected cluster's member on this host. Host-specific modules may
    # override dataDir/ports/memberName while the shared topology stays in one
    # place per trust zone.
    local.etcd.${cfg.etcdCluster} = {
      enable = lib.mkDefault (cfg.role == "server" && cfg.datastore == "external-etcd" && !cfg.runtimeSecrets.enable);
      serviceName = lib.mkDefault "etcd";
      memberName = lib.mkDefault config.networking.hostName;
      ip = lib.mkDefault (if cfg.tlsSans != [ ] then lib.head cfg.tlsSans else "");
      dataDir = lib.mkDefault "${cfg.stateRoot}/etcd";
      initialClusterToken = lib.mkDefault cluster.initialClusterToken;
      sopsFile = lib.mkDefault (relativeRepo.sourcePath cluster.sopsFile);
      secretPrefix = lib.mkDefault cluster.secretPrefix;
      nebulaService = lib.mkDefault (if cfg.nebulaService != null then cfg.nebulaService else cluster.nebulaService);
      members = lib.mkDefault cluster.members;
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.persistRoot}/var/lib/rancher 0700 root root -"
      "d ${cfg.stateRoot}/k3s/containerd 0700 root root -"
    ]
    ++ lib.optionals cfg.storageNode (
      [
        "d /usr/bin 0755 root root -"
        "d /usr/sbin 0755 root root -"
      ]
      ++ longhornCompatRules
    );

    # Mount the local containerd store before k3s starts. Doing it in the
    # service's preStart keeps the ordering after /persist, /persist-state and
    # the tmpfiles directories without a second fragile nested mount unit.
    systemd.services.k3s-secret-preflight = lib.mkIf cfg.preflight.enable {
      description = "Fail-closed preflight for k3s join key, CA, encryption and etcd secrets";
      before = [ "k3s.service" "k3s-agent.service" ];
      after = lib.optional (config.sops.secrets != { }) "sops-install-secrets.service";
      wants = lib.optional (config.sops.secrets != { }) "sops-install-secrets.service";
      path = [ pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        ${lib.concatMapStringsSep "\n" (path: ''
          if [ ! -r ${lib.escapeShellArg path} ] || [ ! -s ${lib.escapeShellArg path} ]; then
            echo "k3s-secret-preflight: required secret unreadable or empty: ${path}" >&2
            exit 1
          fi
        '') preflightSecretFiles}
        echo "k3s-secret-preflight: PASS (${cfg.nodeName})"
      '';
    };

    systemd.services.k3s-identity-fence = lib.mkIf cfg.fence.enable {
      description = "Fence duplicate active k3s node identity ${cfg.nodeName}";
      wantedBy = [ "multi-user.target" ];
      after = [ "k3s.service" "k3s-agent.service" ];
      path = [ pkgs.python3 config.services.k3s.package pkgs.coreutils pkgs.systemd ];
      serviceConfig = {
        Type = "simple";
        Restart = "always";
        RestartSec = "5";
      };
      script = ''
        exec ${pkgs.python3}/bin/python3 ${./k3s-fence.py} \
          --kubectl ${lib.getExe' config.services.k3s.package "k3s"} \
          --node-name ${lib.escapeShellArg cfg.nodeName} \
          --instance-id-file ${lib.escapeShellArg cfg.instanceIdFile} \
          --lease-prefix ${lib.escapeShellArg cfg.fence.leasePrefix} \
          --interval ${toString cfg.fence.intervalSeconds} \
          --stop-command "systemctl stop k3s.service k3s-agent.service"
      '';
    };

    systemd.services.k3s = {
      unitConfig.RequiresMountsFor = lib.concatStringsSep " " (lib.unique [ cfg.persistRoot cfg.stateRoot ]);
      after = lib.optional (cfg.nebulaService != null) cfg.nebulaService
        ++ lib.optional cfg.preflight.enable "k3s-secret-preflight.service";
      wants = lib.optional (cfg.nebulaService != null) cfg.nebulaService
        ++ lib.optional cfg.preflight.enable "k3s-secret-preflight.service";
      requires = lib.optional cfg.preflight.enable "k3s-secret-preflight.service";
      preStart = prepareK3sState;
    };

    # A plain fileSystems bind entry never made it into the image's fstab, so
    # declare the mount unit directly and order it before anything k3s does.
    systemd.mounts = [
      {
        what = "${cfg.persistRoot}/var/lib/rancher";
        where = "/var/lib/rancher";
        type = "none";
        options = "bind";
        wantedBy = [ "local-fs.target" ];
        before = [ "k3s.service" "k3s-agent.service" ];
      }
    ];

    # The cluster datastore is the external three-member etcd cluster, so the
    # backup is an etcdctl snapshot rather than a SQLite file. Every server
    # writes its own snapshot under the persisted server tree, where the host
    # NAS snapshot picks it up. etcdctl snapshot save requires one endpoint;
    # try the members in turn so a snapshot still succeeds during a member
    # outage.
    systemd.services.k3s-etcd-snapshot = lib.mkIf (cfg.etcdSnapshot.enable) {
      description = "Snapshot the ${cfg.etcdCluster} external etcd datastore";
      after = [ "etcd.service" "sops-install-secrets.service" ];
      path = with pkgs; [ coreutils findutils etcd ];
      serviceConfig.Type = "oneshot";
      script = ''
        set -euo pipefail
        dir=/var/lib/rancher/k3s/server/db/snapshots
        install -d -m 0700 "$dir"
        tmp="$dir/.etcd-snapshot.tmp"
        ok=0
        for ep in ${lib.concatMapStringsSep " " etcdEndpoint etcdCfg.members}; do
          rm -f "$tmp"
          if etcdctl --endpoints="$ep" --cacert=${config.sops.secrets.${etcdCfg.caSecretName}.path} --cert=${config.sops.secrets.${etcdCfg.certSecretName}.path} --key=${config.sops.secrets.${etcdCfg.keySecretName}.path} snapshot save "$tmp"; then
            ok=1
            break
          fi
        done
        if [ "$ok" != 1 ]; then
          echo "failed to snapshot etcd from any member" >&2
          exit 1
        fi
        mv "$tmp" "$dir/etcd-${config.networking.hostName}-$(date -u +%Y%m%dT%H%M%SZ).db"
        find "$dir" -maxdepth 1 -name 'etcd-*.db' -type f -mtime +${toString cfg.etcdSnapshot.retainDays} -delete
      '';
    };

    systemd.timers.k3s-etcd-snapshot = lib.mkIf (cfg.etcdSnapshot.enable) {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.etcdSnapshot.schedule;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };

    services.k3s =
      {
        enable = true;
        inherit (cfg) role;
        nodeName = cfg.nodeName;
        nodeIP = lib.mkIf (cfg.tlsSans != [ ]) (lib.head cfg.tlsSans);
        nodeExternalIP = lib.mkIf (cfg.tlsSans != [ ]) (lib.head cfg.tlsSans);
        # Keep image/container setup headroom for large first-time pulls and
        # unpacks on the external links; cancelling CreateContainer leaves
        # containerd name reservations behind and wedges the retries.
        extraKubeletConfig = {
          runtimeRequestTimeout = "10m";
          # Send node lease updates more often so node loss is detected quickly.
          nodeStatusUpdateFrequency = "5s";
        };
        extraFlags = [
          # The VM root filesystem is rebuilt from the image on every start, so
          # /var/lib/rancher would be empty each boot and the node would come up
          # as a brand-new cluster: no nodes, no ingresses, nothing. Keep the
          # control-plane state on the persistent disk instead.
          # Flannel must not autodetect the underlay from the default route:
          # guests can sit on different L2 VLANs (s-k3s-tau on VLAN 4, others
          # on VLAN 2), while every node shares the nebula mesh. Pin the VXLAN
          # underlay to the mesh so cross-node pod traffic stays on one common
          # routed interface (and inherits the mesh MTU).
          "--flannel-iface=${cfg.flannelInterface}"
          # ServiceLB stays enabled so the mail LoadBalancer Service can use
          # k3s's built-in load balancer (Klipper) on the ingress node pool.
          # traefik off: k3s's addon is a one-shot Helm job whose manifest is
          # re-applied on every start, which resets the Service and any
          # hostPort/hostNetwork settings -- the ingress then silently
          # disappears and the edge times out. Traefik is declared in
          # s-k3s-tau/ingress.nix instead.
          # server-only flags: an agent rejects them ("flag provided but not
          # defined: -disable") and fails to start.
        ] ++ lib.optionals (cfg.role == "server") [
          "--disable=traefik"
          "--disable=coredns"
          "--disable=local-storage"
          "--secrets-encryption"
          # A single peer restart can briefly make etcd leader election slow;
          # keep the controller-manager and cloud-controller-manager leases long
          # enough that a transient timeout cannot make the surviving server
          # exit.
          "--kube-controller-manager-arg=leader-elect-lease-duration=60s"
          "--kube-controller-manager-arg=leader-elect-renew-deadline=40s"
          "--kube-controller-manager-arg=leader-elect-retry-period=5s"
          "--kube-controller-manager-arg=node-monitor-grace-period=30s"
          "--kube-cloud-controller-manager-arg=leader-elect-lease-duration=60s"
          "--kube-cloud-controller-manager-arg=leader-elect-renew-deadline=40s"
          "--kube-cloud-controller-manager-arg=leader-elect-retry-period=5s"
        ] ++ lib.optionals (cfg.role == "server" && cfg.datastore == "external-etcd") [
          # Each server's API/controller client uses its own local etcd plus
          # the always-on datastore member only. Including the other k3s VM in
          # this list makes every client stall on a dead peer when that VM is
          # down, which can make the controller-manager lose its lease and take
          # the whole surviving k3s server down with it.
          "--datastore-endpoint=${lib.concatStringsSep "," etcdEndpoints}"
          "--datastore-cafile=${if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.caFile else config.sops.secrets.${etcdCfg.caSecretName}.path}"
          "--datastore-certfile=${if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.caFile else config.sops.secrets.${etcdCfg.certSecretName}.path}"
          "--datastore-keyfile=${if cfg.runtimeSecrets.enable then cfg.runtimeSecrets.caFile else config.sops.secrets.${etcdCfg.keySecretName}.path}"
        ] ++ lib.optionals (cfg.role == "server") (map (san: "--tls-san=${san}") cfg.tlsSans);

        # Traefik is k3s's own ingress and is maintained with k3s; ingress-nginx is
        # being retired by the Kubernetes project, so this deliberately does not
        # declare it. ServiceLB stays enabled and is restricted to the ingress
        # node pool via the documented svccontroller.k3s.cattle.io/enablelb label.
      }
      // lib.optionalAttrs (cfg.role == "server") {
        tokenFile = serverTokenPath;
      }
      // lib.optionalAttrs (cfg.role == "agent" && cfg.serverAddr != null) {
        inherit (cfg) serverAddr;
      }
      // lib.optionalAttrs (cfg.tokenFile != null) {
        inherit (cfg) tokenFile;
      }
      // lib.optionalAttrs (cfg.role == "agent" && cfg.tokenFile == null && cfg.runtimeSecrets.enable) {
        tokenFile = cfg.runtimeSecrets.tokenFile;
      }
      // lib.optionalAttrs (cfg.role == "server") {
        autoDeployCharts.longhorn = {

          name = "longhorn";
          repo = "https://charts.longhorn.io";
          version = "1.13.0";
          hash = "sha256-5X8BDSqLzw2luLA//s9Jxbw13cJmNYjOjyK3VnthM+0=";
          targetNamespace = "longhorn-system";
          createNamespace = true;
          values = {
            persistence = {
              defaultClass = true;
              defaultClassReplicaCount = 2;
              defaultFsType = "ext4";
              reclaimPolicy = "Retain";
              volumeBindingMode = "Immediate";
            };
            defaultSettings = {
              # Longhorn stores this setting as a JSON string, not an attrset.
              defaultReplicaCount = ''{"v1":"2","v2":"2"}'';
              storageOverProvisioningPercentage = 150;
              storageMinimalAvailablePercentage = 5;
              nodeDownPodDeletionPolicy = "delete-both-statefulset-and-deployment-pod";
              autoDeletePodWhenVolumeDetachedUnexpectedly = true;
              replicaSoftAntiAffinity = false;
              # The nodes have no topology.kubernetes.io/zone label, so
              # Longhorn treats them as one zone; strict zone anti-affinity
              # would forbid the second replica. Keep node anti-affinity strict.
              replicaZoneSoftAntiAffinity = true;
              upgradeChecker = false;
            };
            longhornUI.replicas = 1;
            # Keep the Longhorn controllers able to take over on the surviving
            # node: two replicas of each CSI controller with hard anti-affinity
            # (one per node). The longhorn-global-manager Deployment is replaced
            # by a DaemonSet below: a Deployment with required anti-affinity and
            # two replicas deadlocks its own rolling update (maxSurge wants a
            # third pod that cannot schedule), while a DaemonSet is always one
            # per node and rolls node-by-node.
            csi = {
              podAntiAffinityPreset = "hard";
              attacherReplicaCount = 2;
              provisionerReplicaCount = 2;
              resizerReplicaCount = 2;
              snapshotterReplicaCount = 2;
            };
            longhornGlobalManager.replicas = 0;
            extraObjects = [
              {
                apiVersion = "apps/v1";
                kind = "DaemonSet";
                metadata = {
                  name = "longhorn-global-manager-ha";
                  namespace = "longhorn-system";
                  labels.app = "longhorn-global-manager";
                };
                spec = {
                  selector.matchLabels.app = "longhorn-global-manager";
                  updateStrategy = {
                    type = "RollingUpdate";
                    rollingUpdate.maxUnavailable = 1;
                  };
                  template = {
                    metadata.labels.app = "longhorn-global-manager";
                    spec = {
                      serviceAccountName = "longhorn-service-account";
                      priorityClassName = "longhorn-critical";
                      tolerations = [
                        {
                          key = "node-role.kubernetes.io/control-plane";
                          operator = "Exists";
                          effect = "NoSchedule";
                        }
                      ];
                      containers = [
                        {
                          name = "longhorn-global-manager";
                          image = "docker.io/longhornio/longhorn-manager:v1.13.0";
                          imagePullPolicy = "IfNotPresent";
                          command = [ "longhorn-manager" "-d" "global" ];
                          ports = [
                            {
                              containerPort = 9505;
                              name = "healthz";
                            }
                          ];
                          readinessProbe.httpGet = {
                            path = "/v1/healthz";
                            port = 9505;
                          };
                          livenessProbe.httpGet = {
                            path = "/v1/healthz";
                            port = 9505;
                          };
                          env = [
                            {
                              name = "POD_NAME";
                              valueFrom.fieldRef.fieldPath = "metadata.name";
                            }
                            {
                              name = "POD_NAMESPACE";
                              valueFrom.fieldRef.fieldPath = "metadata.namespace";
                            }
                          ];
                        }
                      ];
                    };
                  };
                };
              }
            ];
          };
        };
      };

    networking.firewall = {
      allowedTCPPorts = [
        80 # ingress HTTP (and ACME HTTP-01 if a service still needs it)
        443 # ingress HTTPS
        8000 # traefik web entrypoint when it runs with host networking
        8443 # traefik websecure entrypoint
        6443 # API, reachable over nebula only
      ];
      allowedUDPPorts = [
        8472 # flannel/vxlan between nodes
      ];
      # The nodes reach each other over the mesh, not over the LAN.
      checkReversePath = lib.mkForce false;
      # klipper-lb DNATs the LoadBalancer address to a pod IP, which is
      # *forwarded* traffic: with the forward filter on, the ingress address
      # accepts connections and never delivers them (504 at the edge).
      filterForward = lib.mkForce false;
    };
  };
}
