{ config
, lib
, pkgs
, ...
}:
{
  services.ollama = {
    enable = true;
    package = lib.mkDefault pkgs.ollamaForHost;

    # ARTEX/PentAGI require at least 32K context; Ollama's default runtime
    # context (4096) makes even a short chat fail with "prompt is longer than
    # the context length currently available to the model".
    environmentVariables.OLLAMA_CONTEXT_LENGTH = "32768";

    # Remove installed models that are no longer declared in `loadModels`, so
    # the model store converges on the declared list (the heavy and the
    # workstation model sets alike) instead of accumulating every model ever
    # pulled.
    #
    # `syncModels` deletes every installed model when `loadModels` is empty, so
    # it is only enabled when a list is declared. The s-llm-inference container
    # shares the host's model store and declares no list; the host's
    # ollama-model-loader is the single writer that syncs that store.
    syncModels = lib.mkDefault (config.services.ollama.loadModels != [ ]);
  };

  # `ollama rm` only deletes blobs referenced by a manifest, so staging
  # leftovers such as `blobs/split-gguf-*` from obsolete split-GGUF imports
  # survive `syncModels`. Prune every store entry not referenced by a remaining
  # manifest after the model loader finishes. The loader is the single writer
  # for this store, so pruning it directly is safe once it has succeeded.
  systemd.services = lib.mkIf
    (
      config.services.ollama.enable && config.services.ollama.syncModels
    )
    {
      ollama-models-gc = {
        description = "Remove unreferenced Ollama model store entries";
        after = [ "ollama-model-loader.service" ];
        serviceConfig = {
          Type = "oneshot";
        };
        script = ''
          exec ${lib.getExe pkgs.python3} ${./ollama-models-gc.py} \
            ${lib.escapeShellArg config.services.ollama.modelsDir}
        '';
      };

      ollama-model-loader.onSuccess = [ "ollama-models-gc.service" ];
    };
}
