{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.nix.remoteBuilderServer;
in
{
  options.local.nix.remoteBuilderServer = {
    enable = lib.mkEnableOption "serve this host as an ssh-ng remote builder to other hosts";

    emulateSystems = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Foreign systems to emulate via binfmt (e.g. `aarch64-linux`) so this x86_64 builder can build for them.";
    };

    cacheSigningKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Path to a binary-cache signing key (`name:base64-ed25519-secret`) used to
        sign every path this builder realises, so clients can `nix copy` those
        paths to themselves without disabling signature checking.

        This is the missing half of the remote-builder relationship: a builder
        that only realises paths leaves them unsigned, and a client whose
        `require-sigs` defaults to true (all of them) rejects the copy with
        "cannot add path ... because it lacks a signature by a trusted key".
        The key must PERSIST across boots -- regenerating it per boot would
        invalidate the signature of every path signed under the previous key.
        Its public half must be listed in the client's
        `local.nix.remoteBuilderClient.trustedBuilderKeys`.
      '';
    };

    clients = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            # Public key the client uses to authenticate its dedicated
            # remote-builder identity to this host. This is NOT the client's
            # root login key; it is /root/.ssh/id_remote-builder.pub generated
            # once on each client (see profiles.nixos.nix.remote-builder-client).
            key = lib.mkOption {
              type = lib.types.str;
              description = "OpenSSH public key of the client's dedicated remote-builder identity.";
            };
          };
        }
      );
      default = { };
      description = "Client hosts (by name) allowed to offload builds to this builder.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Sign realised paths with a persistent key so clients can copy them in
    # without relaxing `require-sigs`. The file is materialised (from SOPS) by
    # the host module; this only points nix at it.
    nix.settings.secret-key-files = lib.mkIf (cfg.cacheSigningKeyFile != null) [ cfg.cacheSigningKeyFile ];

    # Emulate foreign systems so this x86_64 host can build for them (e.g.
    # aarch64 laptops like l-portal). This also adds the emulated systems to
    # nix.settings.extra-platforms so the daemon accepts them.
    boot.binfmt.emulatedSystems = cfg.emulateSystems;

    # The official NixOS module for serving the store over SSH using the
    # modern `nix-daemon --stdio` (`ssh-ng`) protocol, matching the NixOS wiki's
    # recommended setup. The `nix-ssh` user it creates is a locked system user
    # whose sshd `Match` stanza permits only the store protocol, no shell/TTY/
    # agent/port forwarding.
    nix.sshServe = {
      enable = true;
      protocol = "ssh-ng";
      write = false;
      trusted = true; # adds `nix-ssh` to nix.settings.trusted-users
      keys = lib.mapAttrsToList (_host: c: c.key) cfg.clients;
    };

    # Keep alive what this builder realised for its clients, until the 30-day
    # retention in profiles/nixos/base/maintenance.nix expires it.
    #
    # A CLIENT's `nixos-rebuild --target-host` creates its profile on the
    # CLIENT, not here; the closure this builder produced is referenced by
    # nothing in this store. So the collector sees it as garbage regardless of
    # age, and `nix.gc.options = "--delete-older-than 30d"` does not save it --
    # that option prunes profile GENERATIONS, and there are none here for a
    # remote client.
    #
    # Measured 2026-11-20 on s-sigma (builder for s-nodus): the daily GC deleted
    # 14509 paths / 39.9 GiB including both s-nodus board kernels. Neither is
    # substitutable (cache.nixos.org: 404), so each rebuild is hours of
    # qemu-user emulation on an x86_64 host.
    #
    # Rooting realised `*-nixos-system-*` closures (the first version of this)
    # is not enough, and that gap is what made a kernel rebuild on s-sigma look
    # permanent: with distributed builds the TOPLEVEL is usually assembled on
    # the client, so an offloaded `linux-*` has no system closure beside it and
    # was collected anyway. Every rebuild then recompiled the whole kernel under
    # qemu-user and produced byte-identical output -- same derivation, same
    # path, no root.
    #
    # So root at the moment of realisation instead: `post-build-hook` runs as
    # root after every successful build with `$DRV_PATH`/`$OUT_PATHS` set. A GC
    # root is just a symlink under /nix/var/nix/gcroots (nix manual, "Garbage
    # Collector Roots"), so this costs one `ln` per output and no database work.
    #
    # The hook MUST NOT fail the build: Nix treats a non-zero exit as a build
    # failure, so every step is best-effort and the happy path exits 0.
    nix.settings.post-build-hook = "${pkgs.writeShellScript "root-built-paths" ''
      set -u
      roots=/nix/var/nix/gcroots/built-paths
      [ -n "''${OUT_PATHS:-}" ] || exit 0
      mkdir -p "$roots" 2>/dev/null || exit 0
      for out in $OUT_PATHS; do
        ln -sfn "$out" "$roots/''${out##*/}" 2>/dev/null || true
      done
      exit 0
    ''}";

    systemd.tmpfiles.rules = [
      "d /nix/var/nix/gcroots/built-paths 0755 root root -"
    ];

    # The hook covers builds from now on. This service does the two things a
    # hook cannot: backfill closures realised before the hook existed (or
    # substituted rather than built, which never runs a post-build hook), and
    # expire roots so the directory does not grow without bound.
    #
    # Runs hourly rather than every 15 minutes because it is no longer the
    # primary mechanism -- the hook roots new outputs immediately, so the gap it
    # used to leave (up to 24h between a build and the nightly GC) is closed by
    # construction.
    systemd.services.root-built-paths = {
      description = "Backfill and expire GC roots for paths this builder realised";
      wantedBy = [ "multi-user.target" ];
      after = [ "nix-daemon.service" ];
      wants = [ "nix-daemon.service" ];
      serviceConfig = {
        Type = "oneshot";
        Nice = 19;
      };
      script = ''
        set -eu
        dir=/nix/var/nix/gcroots/built-paths
        [ -d "$dir" ] || exit 0

        # Expire outside the retention window (the link's own mtime, refreshed
        # whenever the hook re-roots a rebuilt path), and drop dangling roots --
        # a root whose target is already gone protects nothing.
        find "$dir" -maxdepth 1 -type l -mtime +30 -delete
        find "$dir" -maxdepth 1 -type l ! -exec test -e {} \; -print -delete

        # Backfill ONCE, when the directory is still empty (first deployment of
        # this mechanism): root the system closures already in the store, so
        # their contents -- kernel, initrd, modules -- are protected by
        # reachability, which is what the old closure scan did.
        #
        # Deliberately not repeated: re-rooting on every scan would keep every
        # closure the store ever held alive forever, defeating the expiry below.
        # A path that was SUBSTITUTED rather than built never runs the hook, but
        # it does not need a root -- it can be fetched again.
        if [ -z "$(ls -A "$dir" 2>/dev/null)" ]; then
          for closure in /nix/store/*-nixos-system-*; do
            [ -e "$closure" ] || continue
            case "$closure" in
              *.drv) continue ;;
            esac
            ln -sfn "$closure" "$dir/$(basename "$closure")"
          done
        fi
      '';
    };

    systemd.timers.root-built-paths = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true;
      };
    };
  };
}
