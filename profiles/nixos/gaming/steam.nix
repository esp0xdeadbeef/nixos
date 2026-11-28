{ config
, lib
, ...
}:

# Steam profile: enables Steam and declares the persistence it needs, so an
# impermanence host that enables this profile also gets the right directories
# persisted without any host-local file.
#
# Steam keeps its install tree, steamapps manifests (`appmanifest_<appid>.acf`),
# Proton prefixes (`compatdata`) and the Vulkan pipeline cache (`shadercache`)
# in `~/.local/share/Steam`. `~/.steam/root` is only a symlink farm into it, so
# persisting the real directory is what matters; Steam recreates the symlinks
# on first launch.
#
# The shader caches are the part that is easy to get wrong. Steam's "shader
# pre-caching" validates `shadercache/<appid>/fozpipelinesv6/`. Fossilize
# replays that cache against the driver caches, and Steam re-stages the whole
# pipeline cache -- ~7 GiB for CS2 -- when it cannot confirm a complete one.
# Those driver caches live outside Steam:
#
#   ~/.cache/nvidia             NVIDIA GLCache
#   ~/.nv                       NVIDIA compute/shader cache
#   ~/.cache/mesa_shader_cache  Mesa (Intel anv, AMD radv) disk cache
#   ~/.cache/fossilize          Fossilize replay database
#   ~/.cache/dxvk, ~/.cache/vkd3d  DXVK/VKD3D state for Proton titles
#
# Losing them on every activation is what makes CS2 look like it is "always
# validating": `steam_pipeline_cache.foz` is re-downloaded on each boot instead
# of being reused.
#
# The Steam tree and the shader caches are large and rewritten wholesale, so
# their persistent-store copies are marked no-COW: btrfs then skips reflink and
# checksum overhead on multi-gigabyte caches that are replaced as a unit.
#
# First activation on a host that already has live caches: the bind mounts
# shadow them, and tmpfiles creates empty store directories. The pre-existing
# `~/.cache/nvidia` and friends are left orphaned in the ephemeral root and
# are garbage-collected on the next rotation. That is harmless -- they only
# cost one shader recompile -- so nothing migrates them. If the live Steam tree
# is already bind-mounted from the store (the common case), no migration is
# needed either.
let
  cfg = config.local.gaming.steam;

  persistedUserDirectories = [
    ".local/share/Steam"
    ".cache/nvidia"
    ".nv"
    ".cache/mesa_shader_cache"
    ".cache/fossilize"
    ".cache/dxvk"
    ".cache/vkd3d"
  ];
in
{
  options.local.gaming.steam = {
    enable = lib.mkEnableOption "Steam, with its persistence requirements declared";

    remotePlay.openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open firewall ports for Steam Remote Play.";
    };

    dedicatedServer.openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open firewall ports for Source Dedicated Server.";
    };

    localNetworkGameTransfers.openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open firewall ports for Steam Local Network Game Transfers.";
    };
  };

  config = lib.mkIf cfg.enable {
    programs.steam = {
      enable = true;
      inherit (cfg)
        remotePlay
        dedicatedServer
        localNetworkGameTransfers;
    };

    # The profile owns its persistence contract; the impermanence profile only
    # consumes contributions. Hosts therefore never list Steam paths, and the
    # impermanence profile never infers Steam from `programs.steam.enable`.
    local.impermanence.contributions.steam = {
      userDirectories = persistedUserDirectories;
      noCowUserDirectories = persistedUserDirectories;
    };
  };
}
