# The fleet binary cache server.
#
# The producer side of `profiles/nixos/nix/binary-cache.nix`: hosts that do not
# have a path should fetch it from here instead of rebuilding it, so the work the
# builders already did is reused fleet-wide instead of being repeated per host.
#
# Two rules this encodes, both learned the hard way elsewhere in this repo:
#
#  1. **The signing key is installed once and never regenerated.** The private
#     half lives in SOPS and is written by sops-nix to a root-only path. Every
#     path signed by a previous key becomes untrusted, so a key generated at boot
#     (the `make-key` service in the old
#     `nixos/server/*/cache-for-vms-and-lxc-containers/` sketch) invalidates the
#     whole cache on every restart -- it serves only until the next reboot and
#     then poisons clients with signatures they cannot verify.
#
#  2. **Serve over the overlay, not a loopback socket.** The old sketch ran
#     nix-serve on a unix socket and bridged it with `socat`, because VMs could
#     not reach the host's port. A host on nebula has a routable address within
#     the mesh, so clients need nothing but that address.
{ config
, lib
, ...
}:
let
  cfg = config.local.nix.cacheServer;
in
{
  options.local.nix.cacheServer = {
    enable = lib.mkEnableOption "serving the fleet binary cache";

    bindAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "100.64.0.16";
      description = ''
        Address nix-serve listens on. Set it to the host's nebula address so
        only mesh members can reach the cache; null would listen on every
        interface, which puts an unsigned-by-anyone HTTP cache on the LAN.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 5000;
      description = "Port nix-serve listens on.";
    };

    secretKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to the cache signing key installed by sops-nix. Not a secret name:
        sops-nix already materialises the value at a known path, and pointing at
        that path keeps the key out of the Nix store.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` for the nebula interface.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.bindAddress != null;
        message = ''
          local.nix.cacheServer.enable is true but bindAddress is null. Binding
          nix-serve to every interface exposes the cache to whatever network the
          host is on; set the nebula address explicitly.
        '';
      }
      {
        assertion = cfg.secretKeyFile != null;
        message = ''
          local.nix.cacheServer.enable is true but no secretKeyFile is set.
          nix-serve would serve paths without signatures, and every client keeps
          `require-sigs` on, so each fetched path would be rejected -- a cache
          that looks healthy and substitutes nothing.
        '';
      }
    ];

    services.nix-serve = {
      enable = true;
      inherit (cfg) port secretKeyFile;
      bindAddress = cfg.bindAddress;
      openFirewall = cfg.openFirewall;
    };

    # nix-serve signs what it serves from the store; the key must be readable by
    # the service and by nothing else. sops-nix writes it 0400 root-owned, which
    # is why the service runs as root rather than a dedicated user.
    nix.settings.secret-key-files = lib.mkIf (cfg.secretKeyFile != null) [ cfg.secretKeyFile ];
  };
}
