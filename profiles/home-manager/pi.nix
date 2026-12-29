{ config, lib, pkgs, ... }:
let
  # Single source of truth for the default agent model, shared with the NixOS
  # agent-model profile so the interactive `pi` default and the router bot agree.
  agentModel = import ../llm-agent-model.nix;

  # Shared pi settings (retry/reconnect, compaction, UI defaults) live in the
  # repo and are merged into each host's runtime settings.json at activation.
  piSettings = ./pi-settings.json;
in
{
  imports = [ ./pi-models.nix ];

  # Seed the interactive `pi` settings from the repo. Pi reads
  # `defaultProvider` / `defaultModel` and the retry/reconnect, compaction and
  # UI defaults from its user settings.json; with no model default it falls
  # back to "Automatic" (an agent host landed on pro while the workstation used
  # flash). settings.json is runtime state that pi rewrites
  # (lastChangelogVersion, `/model` Ctrl+S saves), so it cannot be a read-only
  # store symlink; instead merge pi-settings.json into it on activation. Repo
  # keys win over stale local copies, while runtime-only keys are kept and
  # provider/model are only filled in when absent so a `/model` save survives.
  # Every host that imports this profile therefore shares the same settings.
  home.activation.mergePiSettings = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    settings="${config.home.homeDirectory}/.pi/agent/settings.json"
    defaults=${piSettings}
    jq=${lib.getExe pkgs.jq}
    provider=${lib.escapeShellArg agentModel.provider}
    model=${lib.escapeShellArg agentModel.model}
    if [ ! -f "$settings" ]; then
      if [ -n "''${DRY_RUN_CMD:-}" ]; then
        echo "would seed $settings from $defaults"
      elif mkdir -p "$(dirname "$settings")" \
        && $jq -n --arg p "$provider" --arg m "$model" --slurpfile d "$defaults" \
          '$d[0] + {defaultProvider:$p, defaultModel:$m}' > "$settings.tmp" \
        && mv "$settings.tmp" "$settings"; then
        :
      else
        rm -f "$settings.tmp"
        echo "mergePiSettings: failed to create $settings" >&2
      fi
    elif $jq -e . "$settings" >/dev/null 2>&1; then
      if [ -n "''${DRY_RUN_CMD:-}" ]; then
        echo "would merge $defaults into $settings"
      elif $jq --arg p "$provider" --arg m "$model" --slurpfile d "$defaults" \
        '. * $d[0]
         | .defaultProvider = (.defaultProvider // $p)
         | .defaultModel = (.defaultModel // $m)' \
        "$settings" > "$settings.tmp" \
        && mv "$settings.tmp" "$settings"; then
        :
      else
        rm -f "$settings.tmp"
        echo "mergePiSettings: failed to update $settings" >&2
      fi
    else
      echo "mergePiSettings: $settings is not valid JSON; leaving it unchanged" >&2
    fi
  '';
}
