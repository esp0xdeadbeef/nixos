# Push encrypted k3s etcd snapshots to the offsite rsync target.
#
# Only etcd snapshot files are copied; each is age-encrypted to the operator
# recipient list before leaving the host, and the rsync credentials are a
# dedicated SOPS secret. The receiver never needs cluster secrets.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.backup.offsite;
  esc = lib.escapeShellArg;

  sourceType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Subdirectory name on the offsite target.";
      };
      path = lib.mkOption {
        type = lib.types.str;
        description = "Absolute path of the snapshot directory on this host.";
      };
      optional = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Skip instead of failing when the directory does not exist.";
      };
    };
  };

  pushSource = source: ''
    if [ -d ${esc source.path} ]; then
      out="$staging/${esc source.name}"
      mkdir -p "$out"
      found=0
      while IFS= read -r file; do
        base=$(basename "$file")
        age -R "$recipients" -o "$out/$base.age" "$file"
        found=1
      done < <(find ${esc source.path} -maxdepth 1 -type f -name '*.db' | sort)
      if [ "$found" = 1 ]; then
        rsync -rt --chmod=D700,F600 --password-file="$passfile" \
          "$out/" "rsync://${cfg.authUser}@${cfg.target}:${toString cfg.port}/${cfg.moduleName}/${source.name}/"
      else
        echo "== ${source.name}: no etcd snapshots yet, skipped"
      fi
    else
      ${if source.optional then ''
        echo "== ${source.name}: absent, skipped (${source.path})"
      '' else ''
        echo "error: ${source.name}: snapshot directory missing at ${source.path}" >&2
        exit 1
      ''}
    fi
  '';
in
{
  options.local.backup.offsite = {
    enable = lib.mkEnableOption "offsite encrypted push of etcd snapshots";

    target = lib.mkOption {
      type = lib.types.str;
      default = "100.64.0.15";
      description = "Offsite rsync target Nebula mesh address.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 48730;
      description = "Offsite rsync daemon port.";
    };

    moduleName = lib.mkOption {
      type = lib.types.str;
      default = "k3s";
      description = "Offsite rsync daemon module name.";
    };

    authUser = lib.mkOption {
      type = lib.types.str;
      default = "offsite-k3s";
      description = "Offsite rsync daemon auth user.";
    };

    sopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/offsite-backup.yaml";
      description = "SOPS document holding the rsync password and age recipient list.";
    };

    passwordSecretKey = lib.mkOption {
      type = lib.types.str;
      default = "rsync_password";
      description = "Key containing the rsync password in sopsFile.";
    };

    ageRecipientsSecretKey = lib.mkOption {
      type = lib.types.str;
      default = "age_recipients";
      description = "Key containing newline-separated age recipient public keys in sopsFile.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 03:45:00";
      description = "systemd OnCalendar expression for the offsite push timer.";
    };

    sources = lib.mkOption {
      type = lib.types.listOf sourceType;
      default = [ ];
      description = "Snapshot directories to encrypt and push, each into its own target subdirectory.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.sources != [ ];
        message = "local.backup.offsite is enabled without any sources";
      }
    ];

    sops.secrets.offsite_rsync_password = {
      sopsFile = cfg.sopsFile;
      key = cfg.passwordSecretKey;
      owner = "root";
      group = "root";
      mode = "0400";
    };

    sops.secrets.offsite_age_recipients = {
      sopsFile = cfg.sopsFile;
      key = cfg.ageRecipientsSecretKey;
      owner = "root";
      group = "root";
      mode = "0400";
    };

    systemd.services.offsite-backup = {
      description = "Push encrypted k3s etcd snapshots offsite";
      after = [ "network-online.target" "nebula-mesh.service" "sops-install-secrets.service" ];
      wants = [ "network-online.target" "nebula-mesh.service" "sops-install-secrets.service" ];
      path = with pkgs; [ age coreutils findutils rsync ];
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "10min";
      };
      script = ''
        set -euo pipefail
        exec 9>/run/offsite-backup.lock
        ${pkgs.util-linux}/bin/flock -n 9 || { echo "another offsite backup is running" >&2; exit 0; }
        passfile=${esc config.sops.secrets.offsite_rsync_password.path}
        recipients=${esc config.sops.secrets.offsite_age_recipients.path}
        staging=$(mktemp -d /run/offsite-backup.XXXXXX)
        trap 'rm -rf "$staging"' EXIT
        ${lib.concatMapStrings pushSource cfg.sources}
        echo "offsite snapshot push finished"
      '';
    };

    systemd.timers.offsite-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = "10m";
        Unit = "offsite-backup.service";
      };
    };
  };
}
