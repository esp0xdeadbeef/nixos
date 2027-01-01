{ config
, lib
, osConfig ? null
, pkgs
, ...
}:

let
  os = if osConfig == null then { } else osConfig;
  networkManagerEnabled = os.networking.networkmanager.enable or false;
  i3SpotifyEnabled = config.local.i3.spotify.enable;
  i3SpotifyCommand = config.local.i3.spotify.command;
  swaySpotifyEnabled = config.local.sway.spotify.enable;
  swaySpotifyCommand = config.local.sway.spotify.command;
  displayLayout = lib.attrByPath [ "local" "laptop" "displayLayout" ] { } os;
  xorgDisplayLayoutCommand =
    if
      (displayLayout.enable or false)
      && (displayLayout.xorg.enable or false)
      && displayLayout ? command
    then
      "${displayLayout.command} --backend xorg --watch"
    else
      null;
  swayDisplayLayoutCommand =
    if
      (displayLayout.enable or false)
      && (displayLayout.sway.enable or false)
      && displayLayout ? command
    then
      "${displayLayout.command} --backend sway --watch"
    else
      null;
  displayStartupCommand =
    if config.local.i3.display.startupCommand != null then
      config.local.i3.display.startupCommand
    else
      xorgDisplayLayoutCommand;
  onePasswordGuiEnabled =
    (os.programs._1password-gui.enable or false)
    || hasPackage [
      "1password"
      "1password-gui"
    ];
  onePasswordGuiPackage = os.programs._1password-gui.package or pkgs._1password-gui;
  onePasswordCommand = "${onePasswordGuiPackage}/bin/1password --silent";
  onePasswordSwayCommand = "${pkgs.coreutils}/bin/env NIXOS_OZONE_WL=1 ${onePasswordCommand}";
  packageNames =
    let
      systemPackages = os.environment.systemPackages or [ ];
    in
    map lib.getName (systemPackages ++ (config.home.packages or [ ]));
  hasPackage = names: lib.any (name: lib.elem name packageNames) names;
  hasTeams = hasPackage [ "teams-for-linux" ];
  polkitAutostart = execAlways: ''
    ${execAlways} ${pkgs.runtimeShell} -c '${pkgs.procps}/bin/pgrep -u "$USER" -f polkit-gnome-authentication-agent-1 >/dev/null || exec ${pkgs.polkit_gnome}/libexec/polkit-gnome-authentication-agent-1'
  '';
  autotilingAutostart = execAlways: ''
    ${execAlways} ${pkgs.bash}/bin/bash -c '${pkgs.procps}/bin/pkill -f "[.]autotiling-wrapped" || true; exec ${pkgs.autotiling}/bin/autotiling --splitratio 1.61'
  '';
  spotifyAutostart = execAlways: command: ''
    ${execAlways} ${pkgs.runtimeShell} -c '${pkgs.procps}/bin/pgrep -u "$USER" -x spotify >/dev/null || ${pkgs.procps}/bin/pgrep -u "$USER" -x .spotify-wrappe >/dev/null || ${pkgs.procps}/bin/pgrep -u "$USER" -x spotify_player >/dev/null || exec ${command}'
  '';
  teamsAutostart = execAlways: ''
    ${execAlways} ${pkgs.runtimeShell} -c '${pkgs.procps}/bin/pgrep -u "$USER" -x teams-for-linux >/dev/null || exec ${pkgs.teams-for-linux}/bin/teams-for-linux'
  '';
  onePasswordAutostart = execAlways: command: ''
    ${execAlways} ${pkgs.runtimeShell} -c '${pkgs.procps}/bin/pgrep -u "$USER" -x 1password >/dev/null || ${pkgs.procps}/bin/pgrep -u "$USER" -x 1Password >/dev/null || exec ${command}'
  '';
in
{
  local.tiling.generated.i3.autostart = ''
    exec --no-startup-id ${pkgs.dex}/bin/dex --autostart --environment i3
    exec --no-startup-id ${pkgs.xset}/bin/xset s off -dpms
    ${polkitAutostart "exec_always --no-startup-id"}
    ${lib.optionalString networkManagerEnabled "exec --no-startup-id ${pkgs.networkmanagerapplet}/bin/nm-applet"}
    exec --no-startup-id export XDG_SESSION_TYPE=x11
    exec --no-startup-id xsetroot -solid "#333333"
    exec --no-startup-id ${pkgs.picom}/bin/picom
    ${lib.optionalString (displayStartupCommand != null) "exec --no-startup-id ${displayStartupCommand}"}
    exec --no-startup-id ${pkgs.dunst}/bin/dunst
    exec --no-startup-id ${pkgs.numlockx}/bin/numlockx off
    ${autotilingAutostart "exec_always --no-startup-id"}
    ${lib.optionalString onePasswordGuiEnabled (onePasswordAutostart "exec_always --no-startup-id" onePasswordCommand)}
    ${lib.optionalString i3SpotifyEnabled (spotifyAutostart "exec_always --no-startup-id" i3SpotifyCommand)}
    ${lib.optionalString hasTeams (teamsAutostart "exec_always --no-startup-id")}
  '';

  local.tiling.generated.sway.autostart = ''
    exec ${pkgs.mako}/bin/mako
    ${lib.optionalString (swayDisplayLayoutCommand != null) "exec ${swayDisplayLayoutCommand}"}
    ${lib.optionalString networkManagerEnabled "exec ${pkgs.networkmanagerapplet}/bin/nm-applet --indicator"}
    ${polkitAutostart "exec_always"}
    ${autotilingAutostart "exec_always"}
    # i3's dex --autostart is not available to sway; import the Wayland session
    # environment and start graphical-session.target so Home Manager services
    # (copyq, maestral, geary sync, ...) and XDG autostart daemons start too.
    exec_always ${pkgs.bash}/bin/bash -c '${pkgs.systemd}/bin/systemctl --user import-environment WAYLAND_DISPLAY SWAYSOCK DISPLAY XDG_RUNTIME_DIR; ${pkgs.systemd}/bin/systemctl --user set-environment XDG_CURRENT_DESKTOP=sway XDG_SESSION_TYPE=wayland; ${pkgs.dbus}/bin/dbus-update-activation-environment --systemd WAYLAND_DISPLAY SWAYSOCK DISPLAY XDG_RUNTIME_DIR XDG_CURRENT_DESKTOP XDG_SESSION_TYPE=wayland; ${pkgs.systemd}/bin/systemctl --user start sway-session.target'
    exec_always ${pkgs.bash}/bin/bash -c 'if command -v blueman-applet >/dev/null 2>&1 && ! ${pkgs.procps}/bin/pgrep -u "$USER" -x blueman-applet >/dev/null; then exec blueman-applet; fi'
    exec_always ${pkgs.bash}/bin/bash -c 'if command -v kdeconnectd >/dev/null 2>&1 && ! ( ${pkgs.procps}/bin/pgrep -u "$USER" -x kdeconnectd || ${pkgs.procps}/bin/pgrep -u "$USER" -x .kdeconnectd-wr ) >/dev/null; then exec kdeconnectd; fi'
    exec ${pkgs.bash}/bin/bash -c 'command -v xdg-user-dirs-update >/dev/null 2>&1 && exec xdg-user-dirs-update || true'
    # exec_always also runs on every sway reload, so replace the old Waybar so
    # a reload (Super+Shift+r/c) picks up the new config instead of keeping it.
    exec_always ${pkgs.bash}/bin/bash -c '${pkgs.procps}/bin/pkill -u "$USER" -x waybar >/dev/null 2>&1 || true; ${pkgs.procps}/bin/pkill -u "$USER" -x .waybar-wrapped >/dev/null 2>&1 || true; while ${pkgs.procps}/bin/pgrep -u "$USER" -x waybar >/dev/null || ${pkgs.procps}/bin/pgrep -u "$USER" -x .waybar-wrapped >/dev/null; do ${pkgs.coreutils}/bin/sleep 0.05; done; exec ${pkgs.waybar}/bin/waybar'
    ${lib.optionalString onePasswordGuiEnabled (onePasswordAutostart "exec_always" onePasswordSwayCommand)}
    ${lib.optionalString swaySpotifyEnabled (spotifyAutostart "exec_always" swaySpotifyCommand)}
    ${lib.optionalString hasTeams (teamsAutostart "exec_always")}
  '';
}
