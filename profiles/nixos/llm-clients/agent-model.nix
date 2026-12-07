{ lib, config, ... }:
let
  cfg = config.local.llmClients.agentModel;
in
{
  # The default model every non-interactive agent on this host runs with. This
  # is the *single* declarative source of that choice: hosts that start agents
  # from systemd units (e.g. s-agents' router bot) splice
  # `config.local.llmClients.agentModel.environment` into their units instead
  # of hardcoding a `PROVIDER/MODEL` literal per unit, which is how the value
  # used to drift between the host that starts the agent and the interactive
  # default on a workstation.
  #
  # The default matches the declarative workstation default: the DeepSeek
  # provider's pro model, in Pi's `provider/modelId` form. This is the same
  # model `profiles/home-manager/claude-code.nix` pins as l-esp's agent default
  # (ANTHROPIC_MODEL=deepseek-v4-pro[1m]); the interactive `pi` settings.json
  # on a workstation still carries a leftover `deepseek-flash` and is not the
  # source of truth for what agents should run.
  options.local.llmClients.agentModel = {
    provider = lib.mkOption {
      type = lib.types.str;
      default = "deepseek";
      description = "Provider portion of the default agent model.";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "deepseek-v4-pro";
      description = "Model ID portion of the default agent model.";
    };

    id = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${cfg.provider}/${cfg.model}";
      description = "Default agent model as Pi's `provider/modelId` string.";
    };

    thinkingLevel = lib.mkOption {
      type = lib.types.enum [
        "off"
        "minimal"
        "low"
        "medium"
        "high"
        "xhigh"
        "max"
      ];
      default = "max";
      description = "Default thinking level for non-interactive agents.";
    };

    environment = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = ''
        `NAME=value` environment entries that select the default agent model
        and thinking level. Splice into a systemd unit's `environment` (or a
        serviceConfig Environment) so every agent started by the unit runs the
        host's declared default instead of its own built-in fallback.
      '';
    };
  };

  config.local.llmClients.agentModel.environment = [
    "ROUTER_AGENT_MODEL=${cfg.id}"
    "ROUTER_THINKING=${cfg.thinkingLevel}"
  ];
}
