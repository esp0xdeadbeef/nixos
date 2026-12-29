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
      description = ''
        Foreign systems whose binaries may run through binfmt (e.g.
        `aarch64-linux`) for manual tools on this host. Nix builds are
        deliberately NOT enabled for them: use the host's
        `<host>-cross-x86_64` flake output instead. Letting the daemon accept
        emulated systems makes an accidental native aarch64 graph spawn
        hundreds of qemu-aarch64 workers on an x86_64 builder.
      '';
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
            # Public keys the client may use to authenticate its dedicated
            # remote-builder identity to this host. This is NOT the client's
            # root login key; it is /root/.ssh/id_remote-builder.pub generated
            # on each client (see profiles.nixos.nix.remote-builder-client).
            # A list because a staged rollover trusts the old and new key
            # simultaneously until the old generation is pruned.
            keys = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              description = "OpenSSH public keys of the client's dedicated remote-builder identity.";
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

    # Register binfmt so a single manual foreign-platform tool (for example the
    # aarch64 bootctl invoked by mk-sd-image.sh) can run, but keep those systems
    # OUT of nix.settings.extra-platforms. The NixOS binfmt module otherwise
    # adds them, which makes a detached `nix build .#nixosConfigurations.s-nodus`
    # or a native aarch64 nixos-rebuild re-exec realise the whole graph under
    # qemu-aarch64 (incident on s-sigma 2026-12-27: 1175 qemu-aarch64 processes,
    # load ~100). With extra-platforms unchanged, Nix rejects a foreign-system
    # derivation locally with a platform mismatch instead of emulating it. The
    # cross variants produce x86_64-linux derivations, which build natively.
    boot.binfmt.emulatedSystems = cfg.emulateSystems;
    boot.binfmt.addEmulatedSystemsToNixSandbox = false;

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
      keys = lib.concatLists (lib.mapAttrsToList (_host: c: c.keys) cfg.clients);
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

    # The hook only ever ADDS roots, so something has to expire them or the
    # directory (and therefore the store) grows without bound. That is all this
    # service does.
    #
    # Runs hourly rather than every 15 minutes: the hook roots new outputs
    # immediately, so there is no longer a window between a build and the
    # nightly GC in which an unrooted output could be collected.
    systemd.services.root-built-paths = {
      description = "Expire GC roots for paths this builder realised";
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

        # Deliberately no backfill of closures already in the store.
        #
        # The old scan re-rooted every realised `*-nixos-system-*` on every run,
        # which kept whatever the store had ever held alive: on s-tau that was
        # 4690 roots, including board kernels that will never be built again.
        # The hook covers what is actually worth keeping -- what this builder
        # just realised for a client -- and anything older can go at the next
        # GC; a path that was SUBSTITUTED rather than built never runs the hook
        # but does not need a root either, because it can be fetched again.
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
