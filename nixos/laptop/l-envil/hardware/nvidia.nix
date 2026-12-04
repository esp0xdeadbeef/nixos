{ pkgs
, config
, libs
, ...
}:

{

  # Enable OpenGL
  hardware.graphics = {
    enable = true;
  };

  # Load nvidia driver for Xorg and Wayland
  #services.xserver.videoDrivers = ["nvidia"];
  services.supergfxd.enable = true;

  # Hybrid Optimus GPU: Intel iGPU drives the panel, the NVIDIA dGPU is used
  # on demand via `nvidia-offload`. This is the plain upstream Optimus setup;
  # `powerManagement` is deliberately NOT enabled. It is documented as
  # experimental, and with the open kernel modules 26.11 auto-selects
  # `kernelSuspendNotifier`, which implements a systemd suspend/resume dance
  # that races X/PRIME initialisation at login and aborts the server (SIGSEGV
  # right after glxserver_nvidia loads). Runtime D3 power management is left to
  # the driver defaults instead.
  hardware.nvidia = {
    open = true;
    modesetting.enable = true;
    nvidiaSettings = true;

    prime = {
      offload.enable = true;
      offload.enableOffloadCmd = true;
      intelBusId = "PCI:00:02:0";
      nvidiaBusId = "PCI:01:00:0";
    };
  };

  hardware.nvidia-container-toolkit.enable = true;

  services.xserver.videoDrivers = [ "nvidia" ];

  # Regular Docker
  virtualisation.docker.daemon.settings.features.cdi = true;
  # Rootless
  virtualisation.docker.rootless.daemon.settings.features.cdi = true;

  # cuda runtime
  #environment.systemPackages = [
  #  (pkgs.ollama.override {
  #    acceleration = "cuda";
  #  })
  #];
  #services.ollama.acceleration = "cuda";

}
