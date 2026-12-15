{ config, lib, pkgs, ... }:

let
  cfg = config.local.desktop.legcord;
  legcordSeedPython = pkgs.python3.withPackages (ps: [ ps.plyvel ]);
  legcordSeed = pkgs.writeShellScriptBin "legcord-seed-settings" ''
    exec ${legcordSeedPython}/bin/python3 ${./legcord-seed.py}
  '';
  legcordPersistent = pkgs.writeShellScriptBin "legcord-persistent" ''
    if ! ${pkgs.procps}/bin/pgrep -u "$USER" -f "share/lib/[l]egcord/resources/app.asar" >/dev/null 2>&1; then
      ${legcordSeed}/bin/legcord-seed-settings || true
    fi
    exec ${pkgs.legcord}/bin/legcord \
      --password-store=basic \
      --user-data-dir="$HOME/.config/legcord" \
      "$@"
  '';
in
{
  imports = [
    ./window-manager.nix
  ];

  options.local.desktop.legcord = {
    enable = lib.mkEnableOption "Legcord desktop integration";
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      pkgs.legcord
      legcordPersistent
    ];

    local.tilingManagerSettings.extraConfig = lib.mkAfter ''
      bindsym $mod+F4 exec ${legcordPersistent}/bin/legcord-persistent
      for_window [class="legcord"] move to workspace 5
      exec_always ${pkgs.runtimeShell} -c '${pkgs.procps}/bin/pgrep -u "$USER" -f "share/lib/[l]egcord/resources/app.asar" >/dev/null || exec ${legcordPersistent}/bin/legcord-persistent'
    '';

    local.sway.extraConfig = lib.mkAfter ''
      for_window [app_id="legcord"] move to workspace 5
    '';
  };
}
