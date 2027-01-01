{ config, lib, relativeRepo, ... }:
{
  local.llmClients.agents.packageNames = lib.mkAfter [ "claude-code" ];

  sops.secrets."deepseek-api" = {
    owner = "deadbeef";
    group = "users";
    mode = "0400";
    sopsFile = relativeRepo.sourcePath "secrets/deepseek-${config.networking.hostName}.yaml";
  };

  sops.secrets."xfield-api" = {
    owner = "deadbeef";
    group = "users";
    mode = "0400";
  };
}
