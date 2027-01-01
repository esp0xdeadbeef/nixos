# i3 desktop profile.
#
# The configuration below used to live in
# `library/02-window-manager-i3/default.nix`, a second bundle that this profile
# merely imported -- so the WM was configured in two places and only one of them
# was the profile. Folded here so there is one owner; the jail VM that imported
# the library bundle directly now imports this profile.
{ pkgs, lib, relativeRepo, ... }:
{
  imports = [
    ./session-switch.nix
    (relativeRepo.module "profiles/nixos/packages/window-managers/X-org/packages.nix")
    (relativeRepo.module "profiles/nixos/packages/window-managers/X-org/i3-wm/packages.nix")
  ];

  #############################
  # X11, Desktop and Window Manager
  #############################

  services.autorandr.enable = false;
  programs.dconf.enable = true;

  security.pam.services.i3lock.enable = true;
  services.xserver = {
    enable = true;
    desktopManager = {
      xterm.enable = false;
      xfce = {
        enable = true;
        noDesktop = true;
        enableXfwm = false;
      };
    };
    windowManager.i3 = {
      enable = true;
      extraPackages = with pkgs; [
        dmenu
        i3status
        i3lock
        i3blocks
        autotiling
      ];
    };
    xkb = {
      layout = "us";
      variant = "";
    };
  };
  # Lower priority than mkDefault (1000) so an explicitly enabled sway profile
  # wins, but above the option default null (1500) so i3-only hosts still get it.
  services.displayManager.defaultSession = lib.mkOverride 1100 "none+i3";
  services.displayManager.gdm.enable = true;

  services.gnome.gnome-keyring.enable = true;
}
