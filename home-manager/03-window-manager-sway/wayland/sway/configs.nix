{ config
, lib
, osConfig ? null
, pkgs
, ...
}:

let
  os = if osConfig == null then { } else osConfig;
  networkManagerEnabled = os.networking.networkmanager.enable or false;
  modifier = config.local.sway.modifier;
  generated = config.local.tiling.generated.sway;
  extraConfig = ''
    ${config.local.sway.extraConfig}
    ${config.local.tilingManagerSettings.extraConfig}
  '';
in
{
  home.packages = with pkgs; [
    alacritty
    autotiling
    brightnessctl
    foot
    grim
    mako
    pamixer
    pavucontrol
    polkit_gnome
    slurp
    # system programs.sway wrapper carries --unsupported-gpu; a HM sway package
    # would shadow it on PATH and bring back the proprietary-GPU swaynag banner
    sway-contrib.grimshot
    swayidle
    swaylock
    swappy
    wl-clipboard
    wofi
  ] ++ lib.optionals networkManagerEnabled [
    pkgs.networkmanagerapplet
  ];

  # mako defaults to default-timeout=0, which keeps every notification on
  # screen until dismissed.
  home.file.".config/mako/config".text = ''
    default-timeout=5000
    max-visible=5
  '';

  home.file.".config/sway/config".text = ''
    set $mod ${modifier}

    font pango:monospace 10
    floating_modifier $mod
    focus_follows_mouse no
    gaps inner 2
    gaps outer 2
    smart_gaps on

    set $ws1 "1"
    set $ws2 "2"
    set $ws3 "3"
    set $ws4 "4"
    set $ws5 "5"
    set $ws6 "6"
    set $ws7 "7"
    set $ws8 "8"
    set $ws9 "9"
    set $ws10 "10"

    ${generated.autostart}
    ${generated.keybindings}
    ${generated.windowRules}
    ${generated.bar}
    ${extraConfig}
  '';
}
