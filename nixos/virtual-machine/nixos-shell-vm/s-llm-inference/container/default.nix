{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:

let
  containerName = "${config.networking.hostName}-container";
  containerService = "container@${containerName}";
  hostStatePath = "/var/lib/private/ollama";
  hostModelsPath = "${hostStatePath}/models";
  ollamaPackage = pkgs.ollamaForHost;
  nvidiaPackage = config.hardware.nvidia.package;
  # nvidia_rs exposes the compute device set (GPU, control, UVM); it has no
  # display modeset node and its integrated UVM serves both UVM roles from the
  # single nvidia-rs-uvm device.
  nvidiaDevices = [
    "/dev/nvidia0"
    "/dev/nvidiactl"
    "/dev/nvidia-uvm"
  ];
in
{
  containers.${containerName} = {
    autoStart = true;
    ephemeral = true;
    privateNetwork = true;
    timeoutStartSec = "5min";

    # Match the s-test container networking pattern: the VM owns the VLAN
    # bridge and the container receives one private veth on that bridge.
    extraVeths.veth3.hostBridge = "vlan3";

    allowedDevices = map
      (node: {
        inherit node;
        modifier = "rw";
      })
      [
        "char-nvidia-caps"
        "char-nvidia-frontend"
        "char-nvidia-uvm"
        "char-nvidiactl"
        # nvidia_rs's standard major-195 GPU node and bound UVM alias
        "/dev/nvidia0"
        "/dev/nvidia-uvm"
      ];

    bindMounts =
      lib.genAttrs nvidiaDevices
        (hostPath: {
          inherit hostPath;
          isReadOnly = false;
        })
      // {
        "/dev/nvidia-caps" = {
          hostPath = "/dev/nvidia-caps";
          isReadOnly = false;
        };
        "/run/opengl-driver" = {
          hostPath = "/run/opengl-driver";
          isReadOnly = true;
        };
        # Match the host impermanence layout by sharing the complete Ollama
        # StateDirectory. A nested mount on models prevents systemd from
        # creating the service's state mount.
        "/var/lib/private/ollama" = {
          hostPath = hostStatePath;
          isReadOnly = false;
        };
      };

    config = {
      imports = [
        (relativeRepo.module "profiles/nixos/containers/nixos-container")
        profiles.nixos.workstation.password-cracking
        profiles.nixos.llm.ollama-base
        profiles.nixos.llm.ollama-gpu-ready
        profiles.nixos.llm.ollama-smoke-test
        ./network.nix
        ../ollama-state.nix
      ];

      # Container configs get a fresh nixpkgs instance without the host
      # overlays; inherit them so `pkgs.unstable` / `pkgs.ollamaForHost`
      # resolve the same way as on the host.
      nixpkgs.overlays = config.nixpkgs.overlays;
      nixpkgs.config = {
        inherit (config.nixpkgs.config) cudaCapabilities cudaForwardCompat;
      };

      # Generic ollama-base profile supplies enable/package/host 0.0.0.0/port;
      # this container is the deliberately exposed inference endpoint on vlan3.
      services.ollama = {
        models = "/var/lib/ollama/models";
        environmentVariables.OLLAMA_KEEP_ALIVE = "5m";
      };

      local.llm.ollamaSmokeTest.enable = true;
      networking.firewall.allowedTCPPorts = [ 11434 ];

      environment.systemPackages = [
        ollamaPackage
        nvidiaPackage.bin
        pkgs.curl
      ];

      # The container's ollama service has the same closed DevicePolicy as the
      # host unit; allow the nvidia_rs GPU node and bound UVM alias.
      systemd.services.ollama.serviceConfig.DeviceAllow = [
        "/dev/nvidia0 rwm"
        "/dev/nvidia-uvm rwm"
      ];
    };
  };

  systemd.services.${containerService} = {
    after = [
      "nvidia-persistenced.service"
      "ollama.service"
    ];
    wants = [
      "nvidia-persistenced.service"
      "ollama.service"
    ];
    preStart = lib.mkBefore ''
      for _ in {1..60}; do
        if [[
          -d ${lib.escapeShellArg hostModelsPath}
          && -d /dev/nvidia-caps
          && -e /dev/nvidiactl
          && -e /dev/nvidia-uvm
        ]] && ${nvidiaPackage.bin}/bin/nvidia-smi \
            --query-gpu=uuid \
            --format=csv,noheader >/dev/null 2>&1; then
          runtime_ready=true
          break
        fi
        ${pkgs.coreutils}/bin/sleep 1
      done
      if [[ "''${runtime_ready:-false}" != true ]]; then
        echo "Ollama model store or NVIDIA device nodes did not become ready" >&2
        exit 1
      fi
    '';
  };
}
