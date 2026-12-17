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

  # `cudaCapabilities` makes this host's ollama derivation unique, so it can
  # never be substituted -- it is rebuilt locally on every upgrade. That is
  # normally just slow, but it means a host with custom CUDA capabilities
  # cannot ride out a broken ollama package: the local build fails and takes the
  # whole `nixos-upgrade` with it, on a timer, unattended.
  #
  # That is exactly what happened on l-envil on 2026-11-29:
  #
  #   ggml/src/ggml-cuda/ggml-cuda.cu:102: fatal error: nvml.h: No such file
  #
  # in `ollama-llama-server-cuda_v13` from nixpkgs-unstable. A host without
  # `cudaCapabilities` substitutes a prebuilt ollama and never notices.
  #
  # A warning rather than an assertion: the upstream package will be fixed, and
  # `ollamaPinToStable` is a temporary workaround, not a law. But the failure is
  # silent until an unattended upgrade dies, so it should not be rediscovered
  # from scratch either.
  warnings =
    let
      caps = config.nixpkgs.config.cudaCapabilities or [ ];
    in
    lib.optional (caps != [ ] && !(config.nixpkgs.config.ollamaPinToStable or false)) ''
      ${config.networking.hostName}: nixpkgs.config.cudaCapabilities is set
      (${lib.concatStringsSep " " caps}) but ollamaPinToStable is not, so this
      host builds its own ollama locally instead of substituting it. If
      `pkgs.unstable.ollama-cuda` fails to compile upstream -- as it did on
      2026-11-29 with `nvml.h: No such file` in the cuda_v13 target -- that
      build failure takes the whole unattended nixos-upgrade with it. Set
      `nixpkgs.config.ollamaPinToStable = true` on this host until the upstream
      build works again.
    '';
}
