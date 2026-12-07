{ config, lib, pkgs, ... }:
let
  apiKeyPath = "${config.home.homeDirectory}/.config/sops-nix/secrets/deepseek-api";
  xfieldApiKeyPath = "${config.home.homeDirectory}/.config/sops-nix/secrets/xfield-api";
  # Single source of truth for the default agent model, shared with the NixOS
  # agent-model profile so the interactive `pi` default and the router bot agree.
  agentModel = import ../llm-agent-model.nix;
in
{
  sops.secrets."deepseek-api" = { };
  sops.secrets."xfield-api" = { };

  home.sessionVariables = {
    OPENAI_BASE_URL = "https://api.deepseek.com/v1";
  };

  # Pi model configuration: the built-in deepseek provider and the local
  # ollama endpoint. Pi never writes this file at runtime (its own state lives
  # in models-store.json), so linking it to the flake store keeps it
  # reproducible. The xfield catalogue is NOT pinned here: it changes often, so
  # it is discovered live by the xfield extension installed below.
  home.file.".pi/agent/models.json".source = ./pi-models.json;

  # The xfield provider is registered by an extension that asks the endpoint for
  # its own model list on every refresh (profiles/nixos/llm-clients/pi-providers/
  # xfield.ts). Keeping it out of models.json means the catalogue cannot go
  # stale, and the only maintained artifact is how to read the catalogue. It
  # lives under pi-providers/ (not pi-extensions/, which agents.nix installs on
  # every pi host) so it is only present on hosts that import this profile and
  # therefore have the XFIELD_API_KEY secret. The extension carries no
  # credential; XFIELD_API_KEY is exported from the xfield-api sops secret by the
  # zshenv/profile blocks below.
  home.file.".pi/agent/extensions/xfield.ts".source = ../nixos/llm-clients/pi-providers/xfield.ts;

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
