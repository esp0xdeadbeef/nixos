# Clients of the fleet binary cache.
#
# The fleet rebuilds work another host has already done. Builds are centralised
# onto s-sigma/s-tau, but the resulting store paths never reach the other hosts
# as substitutable artifacts, so every host rebuilds the same flake outputs.
# This profile is the client half of the fix: it points a host at the cache and
# trusts its signing key, and nothing else.
#
# Deliberately OFF by default. Adding a substituter that does not exist yet is
# not harmless: every host would try it first, wait out `connect-timeout`, and
# only then build locally -- a fleet-wide slowdown for a cache that was never
# stood up. A host opts in by setting `local.nix.binaryCache.url` once the cache
# host exists, which is also why `enable` and `url` are separate: the profile
# can be imported and asserted against before it does anything.
#
# `fallback = true` is the load-bearing part. A cache that is down or has not
# been warmed yet must degrade to "build locally", never to "cannot rebuild".
# The substituter is an optimisation, so it may not become a dependency.
{ config
, lib
, ...
}:
let
  cfg = config.local.nix.binaryCache;
in
{
  options.local.nix.binaryCache = {
    enable = lib.mkEnableOption "substituting from the fleet binary cache";

    url = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "http://100.64.0.19:5000";
      description = ''
        Cache endpoint as reachable from this host -- the guest's nebula
        address, not a loopback socket. Clients are on the overlay already, so
        substituting needs no extra network path; the old
        loopback-plus-`socat` arrangement existed only because VMs could not
        reach the host's port.
      '';
    };

    publicKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "s-cache:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ];
      description = ''
        Public half of the cache signing key, in
        `<name>:<base64>` form.

        Additive: `nix.settings.extra-trusted-public-keys` is used rather than
        `trusted-public-keys`, so `cache.nixos.org-1` and the CUDA cache stay
        trusted. Without the matching key every path fetched from the cache is
        rejected -- `require-sigs` defaults to true, and an untrusted signature
        is treated as no signature at all.

        The private half is installed on the cache host from SOPS and must never
        be regenerated per boot: paths signed by a previous key become
        untrusted, so a per-boot key invalidates the whole cache on every
        restart. The old `make-key` service in
        `nixos/server/*/cache-for-vms-and-lxc-containers/` is exactly that bug.
      '';
    };

    priority = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 30;
      description = ''
        Substituter priority. Lower is tried first; cache.nixos.org is 40, so
        the fleet cache is the preferred source for paths it has and
        cache.nixos.org remains the fallback for the rest.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.url != null;
        message = ''
          local.nix.binaryCache.enable is true but local.nix.binaryCache.url is
          null, so the profile would add no substituter and silently do nothing.
          Set the cache host's nebula endpoint, or leave enable = false.
        '';
      }
      {
        assertion = cfg.publicKeys != [ ];
        message = ''
          local.nix.binaryCache.enable is true but no publicKeys are declared.
          Every path fetched from the cache would be rejected because
          `require-sigs` defaults to true, so this would look enabled and
          substitute nothing.
        '';
      }
    ];

    nix.settings = {
      # `extra-*`, not the plain names: this must compose with the existing
      # caches (cache.nixos.org, numtide, the CUDA cache) rather than replace
      # the list. The priority is carried on the substituter URL itself -- the
      # accepted form for ranking one substituter against another -- and is set
      # below cache.nixos.org's 40 so a fleet host prefers a warm local cache
      # and still falls through to the public one for anything it lacks.
      extra-substituters = [ "${cfg.url}?priority=${toString cfg.priority}" ];
      extra-trusted-public-keys = cfg.publicKeys;

      # Fail soft. A cold or unreachable cache costs a local build, not a
      # broken rebuild.
      fallback = true;

      # `connect-timeout` bounds the substituter (curl) phase only. Without it a
      # blackholed cache stalls every build on the TCP SYN timeout before
      # falling back.
      connect-timeout = 5;
    };
  };
}
