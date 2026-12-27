{ config, lib, pkgs, relativeRepo, systemHostName, ... }:
let
  apiKeyPath = "${config.home.homeDirectory}/.config/sops-nix/secrets/deepseek-api";
  xfieldApiKeyPath = "${config.home.homeDirectory}/.config/sops-nix/secrets/xfield-api";
  # Single source of truth for the default agent model, shared with the NixOS
  # agent-model profile so the interactive `pi` default and the router bot agree.
  agentModel = import ../llm-agent-model.nix;

  modelsPath = "${config.home.homeDirectory}/.pi/agent/models.json";
  # Static providers (deepseek, ollama) live in the flake; xfield is discovered
  # live by the script below because its catalogue changes too often to pin.
  staticModels = ./pi-models.json;
  xfieldScript = ./xfield-models.py;

  # Render models.json = static providers merged with the live xfield block.
  # Written to a temp file then moved, so a failed refresh leaves the previous
  # file intact instead of an empty or truncated one.
  # Written to a store script rather than inlined into the systemd unit: the
  # renderer is multi-line, and an ExecStart built with `bash -c
  # '<multi-line>'` is rejected by systemd ("Unbalanced quoting") because
  # systemd does not accept newlines inside a quoted argument. That silently
  # left pi-models-refresh.service unloadable, so the timer could never refresh
  # models.json and the xfield models only ever existed if the activation-time
  # DNS lookup happened to succeed.
  renderModels = pkgs.writeShellScript "pi-models-render" ''
    set -uo pipefail
    out=${lib.escapeShellArg modelsPath}
    tmp="$out.tmp.$$"
    mkdir -p "$(dirname "$out")"
    # The activation runs without the user's shell env, so load the key from the
    # sops secret file rather than relying on XFIELD_API_KEY being exported.
    keyfile=${lib.escapeShellArg xfieldApiKeyPath}
    if [ -r "$keyfile" ]; then
      XFIELD_API_KEY=$(tr -d '\r\n' < "$keyfile")
      export XFIELD_API_KEY
    fi
    xfield_json=$(${lib.getExe pkgs.python3} ${xfieldScript})
    # --argjson avoids the fragile "file then stdin" slurp, which mis-indexes
    # under jq -s and silently dropped the xfield block. Keep the static
    # providers and lay the discovered ones over them by provider id.
    ${lib.getExe pkgs.jq} --argjson xf "$xfield_json" \
      '. as $static | $static * { providers: (($static.providers // {}) * ($xf.providers // {})) }' \
      ${staticModels} > "$tmp" \
      && mv "$tmp" "$out" \
      || { rm -f "$tmp"; echo "pi-models: failed to render $out" >&2; }
  '';
in
{
  sops.secrets."deepseek-api" = {
    sopsFile = relativeRepo.sourcePath "secrets/deepseek-${systemHostName}.yaml";
  };
  sops.secrets."xfield-api" = { };

  home.sessionVariables = {
    OPENAI_BASE_URL = "https://api.deepseek.com/v1";
  };

  # Pi model configuration: the built-in deepseek provider and the local ollama
  # endpoint (static, from the flake) plus the xfield catalogue discovered live
  # from the endpoint. models.json is generated and rewritten at activation and
  # by a timer, so it is NOT a store symlink and the xfield list cannot go stale.
  # Run after sops-nix: the discovery script reads the xfield key from the
  # sops secret file, not the environment, so rendering before sops-nix installs
  # that secret silently writes models.json without any xfield models.
  home.activation.renderPiModels = lib.hm.dag.entryAfter [ "sops-nix" ] ''
    ${renderModels}
  '';

  # Keep the xfield list current without a rebuild: refresh models.json every
  # six hours and once shortly after boot.
  systemd.user.services.pi-models-refresh = {
    Unit.Description = "Refresh pi models.json (xfield catalogue)";
    Service = {
      Type = "oneshot";
      ExecStart = "${renderModels}";
    };
  };
  systemd.user.timers.pi-models-refresh = {
    Unit.Description = "Periodically refresh pi models.json";
    Timer = {
      OnBootSec = "2min";
      OnUnitActiveSec = "6h";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # Seed the interactive `pi` default model. Pi reads `defaultProvider` /
  # `defaultModel` from its user settings.json, and with no default it falls
  # back to "Automatic" -- which had an agent host landing on the pro model
  # while the workstation used flash. settings.json is runtime state that pi
  # rewrites (lastChangelogVersion, `/model` Ctrl+S saves), so it cannot be a
  # read-only store symlink; instead merge the defaults into it on activation,
  # only when a key is absent so a deliberate `/model` save is not clobbered.
  # Every host that imports this profile therefore starts pi on the same model.
  home.activation.seedPiDefaultModel = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    settings="${config.home.homeDirectory}/.pi/agent/settings.json"
    jq=${lib.getExe pkgs.jq}
    provider=${lib.escapeShellArg agentModel.provider}
    model=${lib.escapeShellArg agentModel.model}
    if [ ! -f "$settings" ]; then
      if [ -n "''${DRY_RUN_CMD:-}" ]; then
        echo "would seed $settings with the default pi model"
      elif mkdir -p "$(dirname "$settings")" \
        && $jq -n --arg p "$provider" --arg m "$model" \
          '{defaultProvider:$p, defaultModel:$m}' > "$settings.tmp" \
        && mv "$settings.tmp" "$settings"; then
        :
      else
        rm -f "$settings.tmp"
        echo "seedPiDefaultModel: failed to create $settings" >&2
      fi
    elif $jq -e '.defaultProvider and .defaultModel' "$settings" >/dev/null 2>&1; then
      : # both keys already present; a deliberate /model save is left untouched
    elif $jq -e . "$settings" >/dev/null 2>&1; then
      if [ -n "''${DRY_RUN_CMD:-}" ]; then
        echo "would set the default pi model in $settings"
      elif $jq --arg p "$provider" --arg m "$model" \
        '.defaultProvider = (.defaultProvider // $p)
         | .defaultModel = (.defaultModel // $m)' \
        "$settings" > "$settings.tmp" \
        && mv "$settings.tmp" "$settings"; then
        :
      else
        rm -f "$settings.tmp"
        echo "seedPiDefaultModel: failed to update $settings" >&2
      fi
    else
      echo "seedPiDefaultModel: $settings is not valid JSON; leaving it unchanged" >&2
    fi
  '';

  home.file.".zshenv".text = ''
    # Add user bin to PATH for wrappers (e.g. claude)
    case ":$PATH:" in
      *:"$HOME/.local/bin":*) ;;
      *) export PATH="$HOME/.local/bin:$PATH" ;;
    esac

    # Source home-manager session variables (OPENAI_BASE_URL etc.)
    if [ -f "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh" ]; then
      . "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh"
    fi

    if [ -f ${apiKeyPath} ]; then
      export DEEPSEEK_API_KEY="$(tr -d '\r\n' < ${apiKeyPath})"
    fi
    if [ -f ${xfieldApiKeyPath} ]; then
      export XFIELD_API_KEY="$(tr -d '\r\n' < ${xfieldApiKeyPath})"
    fi
  '';
  home.file.".profile".text = ''
    # Add user bin to PATH for wrappers (e.g. claude)
    case ":$PATH:" in
      *:"$HOME/.local/bin":*) ;;
      *) export PATH="$HOME/.local/bin:$PATH" ;;
    esac

    # Source home-manager session variables (OPENAI_BASE_URL etc.)
    if [ -f "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh" ]; then
      . "${config.home.profileDirectory}/etc/profile.d/hm-session-vars.sh"
    fi

    if [ -f ${apiKeyPath} ]; then
      export DEEPSEEK_API_KEY="$(tr -d '\r\n' < ${apiKeyPath})"
    fi
    if [ -f ${xfieldApiKeyPath} ]; then
      export XFIELD_API_KEY="$(tr -d '\r\n' < ${xfieldApiKeyPath})"
    fi
  '';

  home.file.".config/fish/conf.d/deepseek-api.fish".text = ''
    set -gx OPENAI_BASE_URL "https://api.deepseek.com/v1"

    if test -f ${apiKeyPath}
      set -gx DEEPSEEK_API_KEY (tr -d '\r\n' < ${apiKeyPath})
    end

    if test -f ${xfieldApiKeyPath}
      set -gx XFIELD_API_KEY (tr -d '\r\n' < ${xfieldApiKeyPath})
    end
  '';
}
