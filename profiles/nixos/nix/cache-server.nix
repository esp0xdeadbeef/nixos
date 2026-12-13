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
#
# The server is harmonia, not nix-serve: nix-serve is an unmaintained Perl app
# that needs Nix's Perl bindings, which Nix 2.35 removed. nixpkgs builds
# `nix-serve` with `nix.libs.nix-perl-bindings or null`, so when the bindings
# disappeared it silently produced a package whose Starman master listens but
# whose every worker dies on `Can't locate Nix/Config.pm` -- clients connect and
# then never receive a byte. harmonia is the maintained replacement and signs
# through the same key file.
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
        Address harmonia listens on. Set it to the host's nebula address so
        only mesh members can reach the cache; null would listen on every
        interface, which puts an unsigned-by-anyone HTTP cache on the LAN.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 5000;
      description = "Port harmonia listens on.";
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
          harmonia to every interface exposes the cache to whatever network the
          host is on; set the nebula address explicitly.
        '';
      }
      {
        assertion = cfg.secretKeyFile != null;
        message = ''
          local.nix.cacheServer.enable is true but no secretKeyFile is set.
          harmonia would serve paths without signatures, and every client keeps
          `require-sigs` on, so each fetched path would be rejected -- a cache
          that looks healthy and substitutes nothing.
        '';
      }
    ];

    services.harmonia.cache = {
      enable = true;
      signKeyPaths = lib.optional (cfg.secretKeyFile != null) cfg.secretKeyFile;
      settings = {
        bind = "${cfg.bindAddress}:${toString cfg.port}";
        # Four workers is enough for a fleet of this size; the upstream default
        # in the NixOS module is the same value, repeated here so the cache's
        # concurrency is part of this profile rather than a module default.
        workers = 4;
      };
    };

    # harmonia is socket-activated. The listening address is the nebula address,
    # which does not exist until nebula-mesh has configured its tun device, and
    # sockets.target is reached long before that. IP_FREEBIND lets the socket be
    # created before the address appears; without it the bind fails at boot and
    # a socket unit, unlike a Restart=always service, never retries.
    #
    # Do NOT add `after = [ "nebula-mesh.service" ]` here. The module already
    # puts this socket in sockets.target, and nebula-mesh.service orders after
    # basic.target, which orders after sockets.target -- so the ordering request
    # is a cycle and systemd resolves it by deleting the socket's start job.
    # The unit then stays `enabled` but inactive until the next manual start,
    # which is exactly how the fleet cache disappeared on the 2026-12-13 boot:
    #
    #   sockets.target: Found ordering cycle:
    #   harmonia.socket/start after nebula-mesh.service/start after
    #   basic.target/start after sockets.target/start - after harmonia.socket
    #   sockets.target: Job harmonia.socket/start deleted to break ordering cycle
    #
    # FreeBind is the whole mechanism for "bind an address that is not there
    # yet", and it also survives nebula restarts (the address coming and going)
    # without the socket dying. Ordering would be redundant even if it were not
    # impossible.
    systemd.sockets.harmonia.socketConfig.FreeBind = true;

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

    # harmonia signs what it serves itself. This separate setting is for paths
    # the Nix daemon realises on this host: they must carry the same signature
    # when other hosts copy them directly from the builder.
    nix.settings.secret-key-files = lib.mkIf (cfg.secretKeyFile != null) [ cfg.secretKeyFile ];
  };
}
