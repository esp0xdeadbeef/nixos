# Snapshot persistent state to the NAS.
#
# The state that matters on this fleet lives under /persist: the guests' share
# is a subdirectory of the host's /persist/vm-persists, so a host-side rsync
# reads it directly -- no SSH into a guest, no credentials in a script, and no
# second copy of the NAS password.
#
# Deliberate choices:
#
#   * rsync (not tar/restic): the target is a CIFS share. It has no xattrs and
#     no POSIX ACLs, so `-X`/`-A` would make every run fail. We copy content,
#     mtimes and hard links (`-rltH`), which is what a restore needs.
#   * `--delete` per source, never across the tree: removing a file locally must
#     remove it from the snapshot, but a source that fails to mount must never
#     let rsync delete the backup. Hence the `[ -d "$src" ]` guard and a
#     separate target directory per source.
#   * `RequiresMountsFor` on the NAS root, so a run cannot silently write into
#     the empty autofs mountpoint when the NAS is down; the unit fails and
#     `systemctl --failed` shows it.
#   * `Persistent=true`: a missed run (host off) happens on the next boot.
#
# Restore is documented in docs/backup.md. This module only makes the copy; it
# never writes to a source and never prunes the NAS beyond the files it owns.
{ config, lib, pkgs, ... }:
let
  cfg = config.local.backup.nasMirror;

  esc = lib.escapeShellArg;

  sourceType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "Directory name under <nasRoot>/<cluster>/.";
      };
      path = lib.mkOption {
        type = lib.types.str;
        description = "Absolute path to snapshot (a trailing slash is added).";
      };
      optional = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Skip instead of failing when the path does not exist.";
      };
      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "rsync exclude patterns, relative to `path`.";
      };
    };
  };

  backupOne = source: ''
    if [ -d ${esc source.path} ]; then
      echo "== ${source.name} <- ${source.path}"
      ${pkgs.coreutils}/bin/install -d -m 0750 ${esc "${cfg.nasRoot}/${cfg.cluster}/${source.name}"}
      # No `-l`: CIFS cannot create symlinks, and some are pointers that only
      # resolve inside the guest (the k3s node/agent token links into
      # /var/lib/rancher), which makes `--copy-unsafe-links` fail with "symlink
      # has no referent". Skipping links keeps the run honest: the data that
      # matters (datastore snapshot, TLS material, volumes, mail) is regular
      # files, and the links a guest needs are re-created at boot.
      ${pkgs.rsync}/bin/rsync -rtH --numeric-ids --delete --delete-delay \
        --exclude='*.sock' \
        --info=stats1 \
        ${lib.concatMapStrings (pattern: "--exclude=${esc pattern} ") source.exclude} \
        ${esc "${source.path}/"} ${esc "${cfg.nasRoot}/${cfg.cluster}/${source.name}/"}
    else
      ${if source.optional then ''
        echo "== ${source.name}: absent, skipped (${source.path})"
      '' else ''
        echo "error: ${source.name}: source missing at ${source.path}" >&2
        exit 1
      ''}
    fi
  '';
in
{
  options.local.backup.nasMirror = {
    enable = lib.mkEnableOption "daily rsync snapshot of persistent state to the NAS";

    nasRoot = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/nas/private/backups";
      description = "Directory on the NAS that holds one subdirectory per cluster.";
    };

    mountPoint = lib.mkOption {
      type = lib.types.str;
      default = "/mnt/nas/private";
      description = ''
        The NAS mount itself. `nasRoot` is a directory inside it, so it is not
        a mountpoint; the guard and the mount dependency must name the mount.
      '';
    };

    cluster = lib.mkOption {
      type = lib.types.str;
      default = "k3s";
      description = "Cluster name, used as the directory under nasRoot.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 03:20:00";
      description = "systemd OnCalendar expression for the snapshot.";
    };

    sources = lib.mkOption {
      type = lib.types.listOf sourceType;
      default = [ ];
      description = "Paths to snapshot, each into its own target directory.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.sources != [ ];
        message = "local.backup.nasMirror is enabled without any sources";
      }
    ];

    systemd.services.nas-backup = {
      description = "Snapshot persistent state to the NAS (${cfg.cluster})";
      # Put the NAS in the dependency graph: autofs mounts it on first access,
      # and if the file server is down the unit fails instead of writing into
      # the bare mountpoint.
      unitConfig.RequiresMountsFor = cfg.mountPoint;
      serviceConfig = {
        Type = "oneshot";
        Nice = 10;
        IOSchedulingClass = "idle";
      };
      script = ''
        set -uo pipefail
        exec 9>/run/nas-backup.lock
        ${pkgs.util-linux}/bin/flock -n 9 || { echo "another snapshot is running" >&2; exit 0; }
        ${pkgs.util-linux}/bin/mountpoint -q ${esc cfg.mountPoint} || { echo "error: ${cfg.mountPoint} is not a mountpoint" >&2; exit 1; }
        # The kernel reports the SMB dialect from the mount options, so a
        # working share shows up as cifs, smb2 or smb3 depending on the
        # negotiated version; anything else at that path is not the NAS.
        case "$(${pkgs.coreutils}/bin/stat -f -c %T ${esc cfg.mountPoint})" in
          cifs|smb2|smb3) ;;
          *) echo "error: ${cfg.mountPoint} is not an SMB mount" >&2; exit 1 ;;
        esac
        ${lib.concatMapStrings backupOne cfg.sources}
        echo "snapshot finished: ${cfg.nasRoot}/${cfg.cluster}"
      '';
    };

    systemd.timers.nas-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = "15m";
        Unit = "nas-backup.service";
      };
    };
  };
}
