# Build the admin-app Docker image for a k3s guest on the physical host.
#
# The k3s guests are impermanent nixos-shell VMs whose writable Nix store
# previously lived in a 20 GiB tmpfs. Every runtime sync built the admin-app
# image (and its Nix closure) inside that tmpfs, filling it and breaking the
# sync. The host already mounts its own /nix/store into the guest as the
# read-only lowerdir of /nix/store, so build the image where the host's large,
# long-lived store can hold it and let the guest consume the store path
# directly. This module owns the host half: it watches the guest's shared
# checkouts and publishes a revision-stamped symlink into the guest state
# directory.
{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.k3sGuestImageBuilder;
  envs = [
    "prod"
    "staging"
    "testing"
  ];

  buildScript = pkgs.writeShellApplication {
    name = "k3s-guest-admin-image-builder";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gitMinimal
      pkgs.gnutar
      pkgs.nix
    ];
    text = ''
            set -euo pipefail

            build_env() {
              local guest="$1"
              local env="$2"
              local guest_root="/persist/vm-persists/$guest"
              local checkouts_root="$guest_root/srv/autopersist/checkouts"
              local state_root="$guest_root/srv/autopersist/state"
              local checkout="$checkouts_root/$env"
              local state="$state_root/$env"
              local link="$state/admin-image.tar"
              local record="$state/admin-image.revision"
              local snapshot
              local rev

              if [[ ! -f "$checkout/flake.nix" ]] \
                || ! git -C "$checkout" rev-parse --verify HEAD >/dev/null 2>&1; then
                echo "k3s-image-builder: skipping $guest/$env: no usable checkout at $checkout"
                return 0
              fi

              rev=$(git -C "$checkout" rev-parse HEAD) || return 1
              install -d -m 0755 "$state" || return 1

              if [[ -L "$link" ]] \
                && [[ -f "$(readlink -f "$link")" ]] \
                && [[ -f "$record" ]] \
                && [[ "$(tr -d '[:space:]' < "$record")" == "$rev" ]]; then
                return 0
              fi

              echo "k3s-image-builder: building admin-app image for $guest/$env at $rev"
              snapshot=$(mktemp -d) || return 1
              if ! git -C "$checkout" archive --format=tar "$rev" \
                | tar -x -C "$snapshot"; then
                rm -rf -- "$snapshot"
                return 1
              fi
              if ! nix --extra-experimental-features 'nix-command flakes' \
                build --out-link "$link" "path:$snapshot#admin-image"; then
                rm -rf -- "$snapshot"
                return 1
              fi
              rm -rf -- "$snapshot" || return 1
              printf '%s\n' "$rev" > "$record.tmp" || return 1
              mv -f "$record.tmp" "$record" || return 1
              echo "k3s-image-builder: published $link -> $(readlink -f "$link") for $guest/$env"
            }

            build_web() {
              local guest="$1"
              local guest_root="/persist/vm-persists/$guest"
              local checkout="$guest_root/srv/www/source"
              local state="$guest_root/srv/www/state"
              local link="$state/web-image.tar"
              local tag_file="$state/web-image.tag"
              local rev_file="$state/web-image.revision"
              local snapshot webpkg expr image rev

              if [[ ! -f "$checkout/flake.nix" ]] \
                || ! git -C "$checkout" rev-parse --verify HEAD >/dev/null 2>&1; then
                echo "k3s-image-builder: skipping web $guest: no usable checkout at $checkout"
                return 0
              fi
              rev=$(git -C "$checkout" rev-parse HEAD) || return 1
              install -d -m 0755 "$state" || return 1
              if [[ -L "$link" ]] \
                && [[ -f "$(readlink -f "$link")" ]] \
                && [[ -f "$tag_file" ]] \
                && [[ -f "$rev_file" ]] \
                && [[ "$(tr -d '[:space:]' < "$rev_file")" == "$rev" ]]; then
                return 0
              fi
              echo "k3s-image-builder: building web image for $guest at $rev"
              snapshot=$(mktemp -d) || return 1
              if ! git -C "$checkout" archive --format=tar "$rev" \
                | tar -x -C "$snapshot"; then
                rm -rf -- "$snapshot"
                return 1
              fi
              if ! webpkg=$(nix --extra-experimental-features 'nix-command flakes' \
                build --no-link --print-out-paths --option builders "" \
                --no-update-lock-file --no-write-lock-file "path:$snapshot#default"); then
                rm -rf -- "$snapshot"
                return 1
              fi
              expr=$(mktemp --suffix=.nix) || { rm -rf -- "$snapshot"; return 1; }
              cat > "$expr" <<EOF
      let
        nixos = builtins.getFlake "path:/home/deadbeef/github/nixos";
        pkgs = nixos.inputs.nixpkgs.legacyPackages.x86_64-linux;
      in
      import (nixos.outPath + "/nixos/virtual-machine/nixos-shell-vm/s-k3s-web-image.nix") { inherit pkgs; } {
        webPackage = builtins.storePath "$webpkg";
        revision = "$rev";
      }
      EOF
              if ! image=$(nix --extra-experimental-features 'nix-command flakes' \
                build --impure --no-link --print-out-paths --option builders "" \
                --no-update-lock-file --no-write-lock-file --expr "import $expr"); then
                rm -f -- "$expr"
                rm -rf -- "$snapshot"
                return 1
              fi
              rm -f -- "$expr"
              rm -rf -- "$snapshot"
              ln -sfn "$image" "$link"
              printf 'k3s-web:%s\n' "$rev" > "$tag_file.tmp" || return 1
              mv -f "$tag_file.tmp" "$tag_file" || return 1
              printf '%s\n' "$rev" > "$rev_file.tmp" || return 1
              mv -f "$rev_file.tmp" "$rev_file" || return 1
              echo "k3s-image-builder: published web image for $guest -> $(readlink -f "$link")"
            }

            rc=0
            for guest in ${lib.concatStringsSep " " cfg.guests}; do
              for env in ${lib.concatStringsSep " " envs}; do
                if ! build_env "$guest" "$env"; then
                  echo "k3s-image-builder: failed to build admin-app image for $guest/$env" >&2
                  rc=1
                fi
              done
            done
            for guest in ${lib.concatStringsSep " " cfg.webGuests}; do
              if ! build_web "$guest"; then
                echo "k3s-image-builder: failed to build web image for $guest" >&2
                rc=1
              fi
            done
            exit "$rc"
    '';
  };
in
{
  options.local.k3sGuestImageBuilder = {
    enable = lib.mkEnableOption "host-side admin-app image builds for a k3s guest";
    guests = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "s-k3s-tau" "s-k3s-tau-prod" ];
      description = ''
        The nixos-shell k3s guests on this host whose shared checkouts are built
        into this host's Nix store.
      '';
    };

    webGuests = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "s-k3s-sigma-prod" ];
      description = ''
        Guests whose /persist/srv/www checkout is built into the k3s web image.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.k3s-guest-admin-image-builder = {
      description = "Build the k3s guest admin-app images in the host Nix store";
      unitConfig.RequiresMountsFor = [ "/persist" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe buildScript;
        Nice = 10;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "10min";
      };
    };

    systemd.timers.k3s-guest-admin-image-builder = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "30s";
        OnUnitActiveSec = "30s";
        AccuracySec = "5s";
      };
    };
  };
}
