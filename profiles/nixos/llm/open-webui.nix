{ lib, pkgs, profiles, ... }:

# Open WebUI runs as the normal user's systemd service from the nixpkgs package
# instead of a podman container. The container image used to be pulled from
# ghcr.io on every boot because /var/lib/containers is on the impermanent root.
# The nixpkgs package comes from the flake's nixpkgs input, so `nix flake
# update` updates its version and hashes together with the rest of the tree.
let
  stateDir = "/persist/var/lib/open-webui";
in
{
  systemd.services.open-webui = {
    description = "Open WebUI (native nixpkgs package)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    wants = [ "network.target" ];

    environment = {
      HOME = stateDir;
      DATA_DIR = "${stateDir}/data";
      STATIC_DIR = "${stateDir}/static";
      WEBUI_URL = "http://localhost:3000";
      OLLAMA_BASE_URL = "http://127.0.0.1:11434";
      # Use an Ollama-hosted embedding model instead of downloading a local
      # sentence-transformers model from Hugging Face on first start.
      RAG_OLLAMA_BASE_URL = "http://127.0.0.1:11434";
      EMBEDDING_ENGINE = "ollama";
      EMBEDDING_MODEL = profiles.nixos.llm.model-sets.embedding;
      RAG_EMBEDDING_ENGINE = "ollama";
      RAG_EMBEDDING_MODEL = profiles.nixos.llm.model-sets.embedding;
      RAG_EMBEDDING_MODEL_AUTO_UPDATE = "False";
      RAG_RERANKING_MODEL_AUTO_UPDATE = "False";
      HF_HUB_OFFLINE = "1";
      SCARF_NO_ANALYTICS = "True";
      DO_NOT_TRACK = "True";
      ANONYMIZED_TELEMETRY = "False";
    };

    serviceConfig = {
      User = "deadbeef";
      Group = "users";
      WorkingDirectory = stateDir;
      ExecStart = "${lib.getExe pkgs.open-webui} serve --host 127.0.0.1 --port 3000";
      Restart = "on-failure";
      RestartSec = "5s";
      UMask = "0077";
    };
  };

  systemd.tmpfiles.rules = [
    "d ${stateDir} 0700 deadbeef users -"
    "d ${stateDir}/data 0700 deadbeef users -"
    "d ${stateDir}/static 0700 deadbeef users -"
  ];
}
