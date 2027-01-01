{ config
, lib
, pkgs
, ...
}:
let
  resolvedUser = config.local.users.primary.resolvedName or null;
  primaryUser = if resolvedUser == null then "deadbeef" else resolvedUser;
  hook = pkgs.writeShellScript "pi-models-ollama-hook" ''
    export PI_MODELS_SYSTEMCTL=${lib.escapeShellArg (lib.getExe' pkgs.systemd "systemctl")}
    export PI_MODELS_RUNUSER=${lib.escapeShellArg (lib.getExe' pkgs.util-linux "runuser")}
    export PI_MODELS_ID=${lib.escapeShellArg (lib.getExe' pkgs.coreutils "id")}
    exec ${pkgs.bash}/bin/bash ${../../home-manager/pi-models-ollama-hook.sh} "$@"
  '';
  hookCommand = "${hook} ${primaryUser}";
in
{
  services.ollama = {
    enable = true;
    package = lib.mkDefault pkgs.ollamaForHost;
    # Generic Ollama-host profile: every host listens on all interfaces so the
    # listener shape is uniform; the NixOS firewall remains the single exposure
    # control (closed unless a host explicitly allows 11434 on specific
    # interfaces or globally).
    host = lib.mkDefault "0.0.0.0";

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

  # Runtime endpoint fact for the generic pi model loader: the local port is
  # whatever services.ollama actually binds, not a constant in the loader.
  environment.etc."pi-models/ollama-local.json".text = builtins.toJSON {
    host = config.networking.hostName;
    baseUrl = "http://localhost:${toString config.services.ollama.port}";
  };

  # All Ollama hosts bind 0.0.0.0; the firewall is the exposure control. Allow
  # the local sandbox bridges on every host, never overlay/Wi-Fi/LAN. Only
  # deliberately exposed endpoints (s-llm-inference container) add the global
  # allowedTCPPorts = [ 11434 ] on top.
  networking.firewall.interfaces.podman0.allowedTCPPorts = [ config.services.ollama.port ];
  networking.firewall.interfaces.virbr0.allowedTCPPorts = [ config.services.ollama.port ];

  # `ollama rm` only deletes blobs referenced by a manifest, so staging
  # leftovers such as `blobs/split-gguf-*` from obsolete split-GGUF imports
  # survive `syncModels`. Prune every store entry not referenced by a remaining
  # manifest after the model loader finishes. The loader is the single writer
  # for this store, so pruning it directly is safe once it has succeeded.
  systemd.services = lib.mkMerge [
    {
      # Event hook: ollama start/stop immediately triggers the user's pi models
      # refresh so models appear/disappear without waiting for the 6h timer.
      ollama.serviceConfig = {
        ExecStartPost = [ hookCommand ];
        ExecStopPost = [ hookCommand ];
      };
    }
    (lib.mkIf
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
      })
  ];
}
