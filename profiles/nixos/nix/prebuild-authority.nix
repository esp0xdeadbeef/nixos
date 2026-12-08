# The fleet prebuild: warm every host's toplevel on a timer, so a client asks a
# warm cache instead of compiling.
#
# Two modes, from `improvement.md` ("Multi-site build coordination"):
#
#   * authority (`mirrorFrom = null`) -- BUILD the fleet closure and publish it
#     to the signed cache. Exactly one host runs this; two independent builders
#     would enumerate the same closure and start the same derivations
#     concurrently, and nothing in nix-serve offers a claim or lock.
#   * mirror (`mirrorFrom = "<store uri>") -- PULL the same closure from the
#     authority. It never builds, so a mirror cannot duplicate or race the
#     authority's work; a path the authority has not realised yet fails the run
#     and is retried on the next tick (the stamp is only written on success).
#
# Both modes are cheap when nothing changed: `flake.lock` is the job identity,
# so an unchanged lock costs one hash comparison.
#
# Off by default: enabling the building mode on two hosts at once is exactly the
# race above, and enabling either mode where there is no cache does nothing.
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

        A mirror should run roughly TWELVE HOURS after the authority it pulls
        from (`15:30` against `03:30`), not a couple of hours: the two windows
        must never overlap, or the mirror asks for closures the authority is
        still building and records a partial run. `randomizedDelaySec` jitters
        each run inside that gap.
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

    mirrorFrom = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "http://100.64.0.16:5000";
      description = ''
        Store URI to PULL the fleet closure from instead of building it. Set it
        on a mirror; leave it null on the build authority.

        The usual value is the fleet cache's endpoint
        (`library/binary-cache-identities.nix`, `caches.fleet.url`): importing
        this profile also subscribes the host to that cache, which is what makes
        the pulled paths pass `require-sigs`.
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
        # hosts, which are alternative evaluations of the same machine. Warming
        # those would pull a whole cross-built closure into the store (no
        # cache.nixos.org substitution for it) and never serve the native
        # rebuild it was meant to speed up.
        hosts="$(${pkgs.nix}/bin/nix eval --raw "${cfg.flakeRef}#lib.hosts" \
          --apply 'as: builtins.concatStringsSep "\n" (builtins.attrNames as)')"

        # One command per mode, so the loop below is identical for both.
        # `build` compiles and (with the builder's post-build hook) roots the
        # result so the cache keeps it; `copy --from` only transfers paths the
        # authority already realised, and never builds.
        realise() {
          ${if cfg.mirrorFrom == null then ''
            ${pkgs.nix}/bin/nix build --keep-going --no-link "$1"
          '' else ''
            ${pkgs.nix}/bin/nix copy --from ${lib.escapeShellArg cfg.mirrorFrom} "$1^*"
          ''}
        }

        built=0
        failed=""
        for host in $hosts; do
          if drv="$(${pkgs.nix}/bin/nix eval --raw \
              "${cfg.flakeRef}#nixosConfigurations.$host.config.system.build.toplevel.drvPath" 2>/dev/null)"; then
            echo "fleet-prebuild: ${if cfg.mirrorFrom == null then "building" else "pulling"} $host"
            if realise "$drv"; then
              built=$((built + 1))
            else
              failed="$failed $host"
            fi
          else
            echo "fleet-prebuild: $host has no evaluable toplevel, skipping" >&2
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
