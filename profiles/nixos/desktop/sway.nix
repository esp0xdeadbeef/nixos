# Sway (Wayland) desktop profile.
#
# The configuration below used to live in
# `library/03-window-manager-sway/default.nix`, a second bundle that this profile
# merely imported -- so the WM was configured in two places and only one of them
# was the profile. Folded here so there is one owner.
{ lib, pkgs, ... }:
{
  imports = [ ./session-switch.nix ];

  environment.systemPackages = with pkgs; [
    grim # screenshot functionality
    slurp # screenshot functionality
    wl-clipboard # wl-copy and wl-paste for copy/paste from stdin / stdout
    mako # notification system developed by swaywm maintainer
    wdisplays
  ];
  services.displayManager.defaultSession = lib.mkDefault "sway";
  services.displayManager.gdm.enable = true;
  # Installs Xwayland in systemPackages; the sway wrapper gets it via
  # programs.sway.xwayland.
  programs.xwayland.enable = true;
  # Enable the gnome-keyring secrets vault.
  # Will be exposed through DBus to programs willing to store secrets.
  services.gnome.gnome-keyring.enable = true;

  programs.sway = {
    enable = true;
    # Suppress the proprietary-NVIDIA-driver swaynag banner; the hybrid setup
    # works fine (PRIME offload is configured for the external displays).
    extraOptions = [ "--unsupported-gpu" ];
    wrapperFeatures.gtk = true;
    xwayland.enable = true;
  };

  fonts = {
    packages = with pkgs; [
      noto-fonts
      noto-fonts-cjk-sans
      noto-fonts-color-emoji
      font-awesome
      source-han-sans
      source-han-serif
    ];
    fontconfig.defaultFonts = {
      serif = [
        "Noto Serif"
        "Source Han Serif"
      ];
      sansSerif = [
        "Noto Sans"
        "Source Han Sans"
      ];
    };
  };
}
