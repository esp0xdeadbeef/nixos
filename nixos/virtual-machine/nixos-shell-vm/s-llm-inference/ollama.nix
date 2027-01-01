{ pkgs, profiles, ... }:

{
  # This standard NixOS Ollama service owns the persistent model store and all
  # internet-facing pulls. The generic ollama-base profile listens on 0.0.0.0;
  # the VM firewall stays closed, so it remains local/VM-only.
  services.ollama = {
    loadModels = profiles.nixos.llm.model-sets.heavy;
    environmentVariables.OLLAMA_KEEP_ALIVE = "5m";
  };

  local.llm.ollamaSmokeTest = {
    enable = true;
    pullModel = false;
  };

  systemd.services.ollama = {
    after = [ "nvidia-persistenced.service" ];
    wants = [ "nvidia-persistenced.service" ];
  };
}
