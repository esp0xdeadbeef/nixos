# Generic unprivileged LXC container profile with a bindfs share and optional
# X2Go GUI access.
#
# The container definition itself (rootfs and config) lives in the user's
# home-relative LXC path (`~/.local/share/lxc/<name>`); this profile owns the
# NixOS side: the bindfs share declaration that generates the sudoers rule and
# shutdown teardown, plus the X2Go client package when GUI access is enabled.
# The matching home-manager profile (`profiles/home-manager/lxc-container`)
# owns the user services that mount the share, start the container and maintain
# the X2Go session.
#
# The host must already import `profiles.nixos.virtualization.lxc` (normally via
# `profiles.nixos.virtualization.host`). This profile does not enable LXC on its
# own, so importing it disabled stays inert.
{ config
, lib
, pkgs
, ...
}:

let
  cfg = config.local.virtualization.lxcContainer;

  resolvedHome =
    if cfg.homeDirectory != null then
      cfg.homeDirectory
    else if cfg.user != null then
      "/home/${cfg.user}"
    else
      null;

  lxcHome =
    if resolvedHome != null then
      "${resolvedHome}/.local/share/lxc"
    else
      null;

  mountTarget =
    if cfg.target != null then
      cfg.target
    else if lxcHome != null then
      "${lxcHome}/${cfg.name}/rootfs/mnt"
    else
      null;

  mountReady = cfg.source != null && cfg.user != null && mountTarget != null;
in
{
  options.local.virtualization.lxcContainer = {
    enable = lib.mkEnableOption "an LXC container with a bindfs share and optional X2Go GUI access";

    x2go.enable = lib.mkEnableOption "X2Go GUI access to the LXC container";

    name = lib.mkOption {
      type = lib.types.str;
      default = "lxc-container";
      description = "LXC container name; the user-side definition lives at ~/.local/share/lxc/<name>.";
    };

    user = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = config.local.users.primary.resolvedName or null;
      defaultText = lib.literalExpression "config.local.users.primary.resolvedName";
      description = "Host user that owns and runs the container.";
    };

    homeDirectory = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = config.local.users.primary.homeDirectory or null;
      defaultText = lib.literalExpression "config.local.users.primary.homeDirectory";
      description = "Home directory of the container user (defaults to /home/<user>).";
    };

    source = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Host directory exposed to the container through bindfs.";
    };

    target = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Mount point inside the container rootfs (defaults to ~/.local/share/lxc/<name>/rootfs/mnt).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.user != null;
        message = "local.virtualization.lxcContainer.user must resolve to a host user.";
      }
      {
        assertion = cfg.source != null;
        message = "local.virtualization.lxcContainer.source must name the host directory to expose.";
      }
    ];

    local.containerNetwork.bindMounts = lib.optionals mountReady [
      {
        source = cfg.source;
        target = mountTarget;
        user = cfg.user;
        container = cfg.name;
      }
    ];

    environment.systemPackages = lib.optionals cfg.x2go.enable [ pkgs.x2goclient ];
  };
}
