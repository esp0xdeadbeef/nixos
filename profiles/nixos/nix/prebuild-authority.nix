# The fleet prebuild: warm every host's toplevel on a timer, so a client asks a
# warm cache instead of compiling.
#
# Per host closure the job is: copy it from a peer if a peer already has it,
# otherwise build it. The fleet cache stays subscribed as well, so a build
# substitutes whatever the cache holds before compiling the rest.
#
# Two servers run it twelve hours apart (`03:30` and `15:30`) with a random delay
# on top, and each lists the other as a copy peer: whichever ran first has the
# closure, so the second copies instead of rebuilding, and neither can start the
# same derivations concurrently. `flake.lock` is the job identity, so an
# unchanged lock costs one hash comparison and a daily tick is free when there is
# nothing to do.
#
# Copying is over `ssh-ng` (both hosts run `nix.sshServe` and already authorise
# each other's `remote-builder` identity), which is why `sshOpts` names that key:
# the generated `/root/.ssh/config` aliases are an artefact of the CLIENT profile
# and a server may not have them.
#
# Off by default: a host with no cache to publish into would build the fleet for
# nothing.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.local.nix.prebuild;
  cacheIdentities = import (relativeRepo.sourceModule "library/binary-cache-identities.nix");

  stampFile = "${cfg.stateDir}/last-built-flake-lock";
in
{
  imports = [ ./binary-cache.nix ];

  options.local.nix.prebuild = {
    enable = lib.mkEnableOption ''
      the fleet prebuild authority: warm every host's toplevel on a timer so the
      binary cache is populated before a client asks for it
    '';

    flakeRef = lib.mkOption {
      type = lib.types.str;
      default = "github:esp0xdeadbeef/nixos";
      description = ''
        Flake to build. A remote ref rather than a local path: the authority
        must build what clients will actually ask for, and a stale local
        checkout would warm a closure nobody wants.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/var/lib/fleet-prebuild";
      description = ''
        Directory holding the "already built for this lock" stamp.

        On persistent storage, because the stamp is the whole optimisation: on a
        non-persistent path every boot would look like a new lock and rebuild
        the fleet for nothing.
      '';
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "03:30";
      description = ''
        When to run. Daily, but the run is cheap when `flake.lock` has not
        changed (one hash comparison), so the timer's frequency is not the cost.

        The second host should run roughly TWELVE HOURS after the first
        (`15:30` against `03:30`): that is long enough for the authority's run to
        finish publishing, so the later run substitutes instead of building, and
        the two windows can never overlap. `randomizedDelaySec` jitters each run
        inside that gap.
      '';
    };

    randomizedDelaySec = lib.mkOption {
      type = lib.types.str;
      default = "1h";
      description = ''
        Random delay added to each timer trigger, so a fleet of hosts does not
        hit the cache, the network or the authority in the same minute
        (thundering herd).

        Random per trigger, not fixed per machine (`FixedRandomDelay` stays off):
        the point is to spread runs, and a machine-stable offset would put the
        same host on the same minute forever. Kept well inside the 12-hour gap
        between the authority and its mirror.
      '';
    };

    copyPeers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ssh-ng://nix-ssh@100.64.0.17" ];
      description = ''
        Store URIs to copy a host closure from before building it. Each peer is
        tried in order; the first one that has the closure wins, and only a
        closure that no peer has is built. Lists the OTHER server in the pair,
        which is what makes the two runs complementary instead of duplicative.
      '';
    };

    sshOpts = lib.mkOption {
      type = lib.types.str;
      default = "-i /root/.ssh/id_remote-builder -o IdentitiesOnly=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new";
      description = ''
        `NIX_SSHOPTS` for the copy attempts: identity and connection bounds for
        `ssh-ng` peers.

        The identity is the host's `remote-builder` key, which the peer already
        authorises. The generated `/root/.ssh/config` aliases belong to the
        client profile and may be absent on a server, so the key is named here
        rather than relying on an alias.
      '';
    };

    cpuQuota = lib.mkOption {
      type = lib.types.str;
      default = "75%";
      description = ''
        Systemd `CPUQuota` for the build unit. The authority shares its machine
        with router VMs and interactive use, so warming gradually is the point;
        it must not saturate the host it runs on.
      '';
    };

    powerOffWhenIdle = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Power the machine off when a run had nothing to do, or finished
        successfully.

        For a box that is switched on to build (the solar case): the early-out
        is what makes "only run it when the sun shines" cheap. Off by default --
        a server that shuts itself down is a surprise, so it is opt-in per host.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Both modes need the fleet cache: the authority publishes into it, and a
    # mirror pulls from it and must trust its signing key (`require-sigs` is on,
    # so an untrusted signature is treated as no signature at all).
    local.nix.binaryCache = {
      enable = true;
      url = cacheIdentities.caches.fleet.url;
      publicKeys = [ cacheIdentities.caches.fleet.publicKey ];
    };

    systemd.services.fleet-prebuild = {
      description = "Warm the fleet closure for the current flake.lock";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # Never restart-loop a build: a failed run is a signal to inspect, and the
      # next timer tick retries with a fresh lock.
      restartIfChanged = false;

      path = [
        pkgs.coreutils
        pkgs.jq
        pkgs.nix
      ];

      # Used by the `nix copy --from` attempts below, not by `nix build`.
      environment.NIX_SSHOPTS = cfg.sshOpts;

      serviceConfig = {
        Type = "oneshot";
        # Yield to everything else on the host.
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUQuota = cfg.cpuQuota;
      };

      script = ''
        set -euo pipefail

        state=${lib.escapeShellArg cfg.stateDir}
        stamp=${lib.escapeShellArg stampFile}
        ref=${lib.escapeShellArg cfg.flakeRef}
        mkdir -p "$state/logs"

        # The lock IS the job identity. There is no database: a change to
        # `flake.lock` is the only thing that creates new work, so one hash
        # comparison decides whether this run has anything to do. `-S` sorts
        # keys so the hash is stable across jq/JSON key ordering.
        lock_hash="$(
          ${pkgs.nix}/bin/nix flake metadata --json "$ref" \
            | ${pkgs.jq}/bin/jq -cS '.locks // {}' \
            | ${pkgs.coreutils}/bin/sha256sum \
            | ${pkgs.coreutils}/bin/cut -d' ' -f1
        )"

        # The cheap early-out before the expensive thing. This is the feature.
        if [ "$(${pkgs.coreutils}/bin/cat "$stamp" 2>/dev/null || true)" = "$lock_hash" ]; then
          echo "fleet-prebuild: $ref already built for $lock_hash"
          ${lib.optionalString cfg.powerOffWhenIdle ''
            ${pkgs.systemd}/bin/systemctl poweroff
          ''}
          exit 0
        fi

        # Enumerate per host instead of one `nix eval --apply`. One broken
        # configuration must not stop the other thirty from being warmed, and a
        # single expression over every host aborts on the first error.
        #
        # `lib.hosts` is the host REGISTRY, not `nixosConfigurations`: the
        # latter also carries the `-cross-<arch>` build variants of the aarch64
        # hosts, which are alternative evaluations of the same machine. ANY
        # aarch64 host is warmed through its `-cross-x86_64` variant: its
        # derivations are x86_64-linux and build natively on the x86_64
        # authority/mirror. Never warm the native aarch64 closure here -- it
        # would need qemu-user (incident on s-sigma 2026-12-27) and is now
        # refused by Nix because addEmulatedSystemsToNixSandbox is off. x86_64
        # hosts keep the native closure.
        hosts="$(${pkgs.nix}/bin/nix eval --raw "${cfg.flakeRef}#lib.hosts" \
          --apply 'as: builtins.concatStringsSep "\n" (builtins.attrNames as)')"

        # Copy from a peer that already has it; only build when none does.
        #
        # Copy the OUTPUT, never `$drv^*`: a peer that has only the
        # derivation (and its input closure) makes `nix copy "$drv^*"`
        # succeed without the realised output. The old form therefore
        # reported "copied" and skipped the build, so a run could finish
        # with every host still missing its toplevel. Copying `$out` fails
        # unless the peer really has the realised closure.
        #
        # `--no-check-sigs` because a peer's own build outputs are unsigned: only
        # s-sigma carries a `cacheSigningKeyFile`, so nothing s-tau builds has a
        # signature to verify, and `require-sigs` would reject the copy. The peer
        # is still authenticated -- ssh-ng over the overlay with a host-specific
        # key that this host authorises -- so this accepts content from a trusted
        # machine, not unsigned content in general. What CLIENTS trust is
        # unaffected: harmonia signs the narinfo with `s-cache-1` when it serves.
        #
        # The durable fix is a builder-cache signing key for s-tau (like
        # s-sigma's, in SOPS) trusted by both hosts, after which this flag can go.
        realise() {
          local drv="$1" out="$2"

          # A previous run may already have realised it locally; the cache
          # being up to date is not a reason to recopy it from a peer.
          if [ -e "$out" ]; then
            echo "fleet-prebuild: already present"
            return 0
          fi

          for peer in ${lib.escapeShellArgs cfg.copyPeers}; do
            if ${pkgs.nix}/bin/nix copy --no-check-sigs --from "$peer" "$out" 2>/dev/null \
              && [ -e "$out" ]; then
              echo "fleet-prebuild: copied from $peer"
              return 0
            fi
          done
          # `$drv^*` is load-bearing: `nix build "$drv"` treats the .drv as an
          # ordinary store path, which already exists, and exits 0 without
          # realising its outputs. The `^*` selects the derivation's outputs.
          ${pkgs.nix}/bin/nix build --keep-going --no-link "$drv^*"
        }

        built=0
        failed=""
        for host in $hosts; do
          attr="$host"
          host_system="$(${pkgs.nix}/bin/nix eval --raw \
            "${cfg.flakeRef}#nixosConfigurations.$host.config.nixpkgs.hostPlatform.system" \
            2>/dev/null || true)"
          if [ -z "$host_system" ]; then
            echo "fleet-prebuild: $host hostPlatform could not be evaluated, skipping" >&2
            failed="$failed $host(eval)"
            continue
          fi
          if [ "$host_system" != "${pkgs.stdenv.hostPlatform.system}" ]; then
            attr="$host-cross-x86_64"
          fi
          toplevel="$(${pkgs.nix}/bin/nix eval --json \
              "${cfg.flakeRef}#nixosConfigurations.$attr.config.system.build.toplevel" \
              --apply 'p: { drv = p.drvPath; out = p.outPath; }' 2>/dev/null || true)"

          if [ -n "$toplevel" ]; then
            drv="$(printf '%s' "$toplevel" | ${pkgs.jq}/bin/jq -r .drv)"
            out="$(printf '%s' "$toplevel" | ${pkgs.jq}/bin/jq -r .out)"
            # Fail loudly before realising a foreign-system graph on an x86_64
            # builder. The cross variants must stay x86_64-linux all the way
            # down; the Nix daemon also refuses them when extra-platforms does
            # not include the target system. Check every derivation, not just
            # the toplevel: one native aarch64 leaf is enough to spawn qemu.
            graph="$(${pkgs.nix}/bin/nix derivation show -r "$drv")"
            foreign="$(printf '%s' "$graph" | ${pkgs.jq}/bin/jq -r \
              --arg want "${pkgs.stdenv.hostPlatform.system}" '
                (.derivations // .)
                | [.[] | .system | select(. != $want and . != "builtin")]
                | unique | join(",")')"
            if [ -n "$foreign" ]; then
              echo "fleet-prebuild: refusing $attr: graph has foreign-system derivations ($foreign), builder is ${pkgs.stdenv.hostPlatform.system}; use the cross attribute, never qemu-user emulation" >&2
              failed="$failed $host(platform)"
              continue
            fi
            echo "fleet-prebuild: warming $attr"
            if realise "$drv" "$out"; then
              built=$((built + 1))
            else
              failed="$failed $host"
            fi
          else
            echo "fleet-prebuild: $attr has no evaluable toplevel, skipping" >&2
            failed="$failed $host(eval)"
          fi
        done

        echo "fleet-prebuild: warmed $built host(s)"

        if [ -n "$failed" ]; then
          # Do NOT stamp a partial run: the next tick retries the whole set,
          # which is cheap because everything already built is in the store.
          echo "fleet-prebuild: incomplete:$failed" >&2
          exit 1
        fi

        # Written only on success, so a failed run never claims its work is done
        # and never skips the retry.
        ${pkgs.coreutils}/bin/printf '%s\n' "$lock_hash" > "$stamp"

        ${lib.optionalString cfg.powerOffWhenIdle ''
          ${pkgs.systemd}/bin/systemctl poweroff
        ''}
      '';
    };

    systemd.timers.fleet-prebuild = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = cfg.randomizedDelaySec;
      };
    };
  };
}
