# Offsite rsync target for encrypted k3s etcd snapshots.
#
# Runs an authenticated rsync daemon bound to a Nebula mesh address so the
# offsite VPS never exposes the receiver on its public NIC. Clients can only
# write ciphertext; restore decrypts with operator age keys.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.backup.offsiteTarget;
  configFile = "/etc/offsite-rsyncd.conf";
in
{
  options.local.backup.offsiteTarget = {
    enable = lib.mkEnableOption "offsite rsync receiver for encrypted k3s snapshots";

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "100.64.0.15";
      description = "Nebula mesh address to bind the rsync daemon to.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 48730;
      description = "rsync daemon TCP port.";
    };

    root = lib.mkOption {
      type = lib.types.str;
      default = "/persist/offsite-backups/k3s";
      description = "Root directory holding one subdirectory per pushed source.";
    };

    moduleName = lib.mkOption {
      type = lib.types.str;
      default = "k3s";
      description = "rsync daemon module name.";
    };

    authUser = lib.mkOption {
      type = lib.types.str;
      default = "offsite-k3s";
      description = "rsync daemon auth user.";
    };

    sopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/offsite-backup.yaml";
      description = "SOPS document containing the rsync daemon password.";
    };

    passwordSecretKey = lib.mkOption {
      type = lib.types.str;
      default = "rsync_password";
      description = "Key containing the rsync daemon password in sopsFile.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets.offsite_rsync_password = {
      sopsFile = cfg.sopsFile;
      key = cfg.passwordSecretKey;
      owner = "root";
      group = "root";
      mode = "0400";
    };

    sops.templates."offsite-rsyncd-secrets" = {
      content = "${cfg.authUser}:${config.sops.placeholder.offsite_rsync_password}\n";
      owner = "root";
      group = "root";
      mode = "0400";
    };

    environment.etc."offsite-rsyncd.conf".text = ''
      pid file = /run/offsite-rsyncd.pid
      port = ${toString cfg.port}
      address = ${cfg.bindAddress}
      use chroot = yes
      uid = 0
      gid = 0
      max connections = 8
      log file = /var/log/offsite-rsyncd.log
      [${cfg.moduleName}]
      path = ${cfg.root}
      comment = Encrypted k3s etcd snapshot offsite copies
      read only = no
      write only = yes
      list = no
      auth users = ${cfg.authUser}
      secrets file = ${config.sops.templates."offsite-rsyncd-secrets".path}
      strict modes = yes
    '';

    systemd.tmpfiles.rules = [
      "d ${cfg.root} 0700 root root -"
    ];

    # Bound to the private Nebula address only; the port is still opened in the
    # firewall because the daemon refuses connections on any other address.
    networking.firewall.allowedTCPPorts = [ cfg.port ];

    systemd.services.offsite-rsyncd = {
      description = "Offsite rsync receiver for encrypted k3s snapshots";
      after = [ "network-online.target" "nebula-mesh.service" "sops-install-secrets.service" ];
      wants = [ "network-online.target" "nebula-mesh.service" "sops-install-secrets.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${pkgs.rsync}/bin/rsync --daemon --no-detach --config=${configFile}";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };
  };
}
