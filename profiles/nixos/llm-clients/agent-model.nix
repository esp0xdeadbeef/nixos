{ lib, config, ... }:
let
  cfg = config.local.llmClients.agentModel;
  # Single source of truth, shared with profiles/home-manager/deepseek.nix.
  default = import ../../llm-agent-model.nix;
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
  # The defaults come from profiles/llm-agent-model.nix, which the interactive
  # `pi` seed in profiles/home-manager/deepseek.nix also reads, so the router
  # bot and an interactive `pi` can never disagree.
  options.local.llmClients.agentModel = {
    provider = lib.mkOption {
      type = lib.types.str;
      default = default.provider;
      description = "Provider portion of the default agent model.";
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = default.model;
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
      default = default.thinkingLevel;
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
