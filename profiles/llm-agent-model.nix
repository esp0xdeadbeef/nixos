# The one place the default DeepSeek agent model is written down. Both the
# NixOS agent-model profile (which exports it as systemd environment for the
# router bot) and the home-manager deepseek profile (which seeds it into pi's
# settings.json as the interactive default) import this, so the router bot and
# an interactive `pi` always agree and there is a single string to change.
#
# Value verified against l-esp: a fresh `pi` session records deepseek-flash.
{
  provider = "deepseek";
  # Pi model id (also the `provider/modelId` suffix used by `--model`).
  model = "deepseek-flash";

  # Pi thinking-level enum value used by the non-interactive agent runner.
  thinkingLevel = "max";
}
