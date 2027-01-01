{ config, lib, ... }:
let
  packageNames = map lib.getName (config.home.packages or [ ]);
  hasPackage = names: lib.any (name: lib.elem name packageNames) names;
  hasTeams = hasPackage [ "teams-for-linux" ];
  commonWindowRules = ''
    for_window [class="google-chrome" class="Google-chrome"] move window to workspace 2
    for_window [class="Chromium" title=".*"] move container to workspace 2
    for_window [class="Spotify"] move to workspace 4
    for_window [title="spotify-player"] move to workspace 4
    for_window [class="X2GoAgent"] move window to workspace 7
    for_window [class="Navigator" class="firefox"] move window to workspace 8
    for_window [class="Firefox"] move window to workspace 8
    for_window [class="firefox"] move window to workspace 8
    for_window [class="dropbox"] move window to workspace 10
    for_window [class="Dropbox"] move window to workspace 10
    for_window [class="Maestral"] move window to workspace 10
    for_window [class="maestral"] move window to workspace 10
  '';
  teamsWindowRule = selector: ''
    for_window [${selector}] move window to workspace 5
  '';
in
{
  local.tiling.generated.i3.windowRules = ''
    ${commonWindowRules}
    for_window [class="discord"] move to workspace 5
    ${lib.optionalString hasTeams (teamsWindowRule ''class="teams-for-linux"'')}
  '';

  local.tiling.generated.sway.windowRules = ''
    ${commonWindowRules}
    for_window [app_id="google-chrome"] move container to workspace 2
    for_window [app_id="Google-chrome"] move container to workspace 2
    for_window [app_id="chromium"] move container to workspace 2
    for_window [app_id="Chromium"] move container to workspace 2
    for_window [app_id="Spotify"] move container to workspace 4
    for_window [app_id="spotify"] move container to workspace 4
    for_window [app_id="firefox"] move container to workspace 8
    for_window [app_id="Firefox"] move container to workspace 8
    for_window [app_id="Navigator"] move container to workspace 8
    for_window [app_id="dropbox"] move container to workspace 10
    for_window [app_id="Dropbox"] move container to workspace 10
    for_window [app_id="Maestral"] move container to workspace 10
    for_window [app_id="maestral"] move container to workspace 10
    for_window [app_id="discord"] move container to workspace 5
    for_window [class="discord"] move container to workspace 5
    ${lib.optionalString hasTeams (teamsWindowRule ''app_id="teams-for-linux"'')}
  '';
}
