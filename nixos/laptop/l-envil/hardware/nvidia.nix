{ pkgs
, config
, libs
, lib
, ...
}:

{

  # Enable OpenGL
  hardware.graphics = {
    enable = true;
  };

  services.supergfxd.enable = true;

  # Hybrid Optimus GPU: the Intel iGPU drives the panel, the NVIDIA dGPU is
  # used for compute (CUDA/ollama/containers) only.
  #
  # Xorg does NOT get an nvidia device here, and PRIME render offload is
  # deliberately OFF. i3 is an X11 session, and the combination used to abort
  # the X server at startup:
  #
  #   (II) NVIDIA: The X server supports PRIME Render Offload.
  #   (EE) Segmentation fault at address 0x0
  #   (EE) Caught signal 11 (Segmentation fault). Server aborting
  #
  # Xorg dies right after glxserver_nvidia finishes loading, before i3 is ever
  # exec'd -- GDM then logs `GdmDisplay: Session never registered, failing` and
  # drops back to the greeter, which looks like i3 crashing. Reproduced on
  # demand with `Xorg :100 -config <generated xserver.conf>`: the segfault lands
  # at the PRIME-offload handshake while the dGPU is runtime-suspended
  # (`nvidia_drm` logs "No compatible format found" / "Cannot find any crtc or
  # sizes" for a dGPU that has no outputs wired to it).
  #
  # The fix keeps `nvidia` in `services.xserver.videoDrivers` -- that flag is
  # what `hardware.nvidia.enabled` is derived from, and it gates the kernel
  # module, `nvidia_uvm`, the nouveau blacklist and the CDI spec, i.e. all of
  # CUDA. Dropping it from `videoDrivers` would silently disable CUDA/ollama.
  # Instead the nvidia *Device* section is removed from the generated X config
  # below, so the X server never loads `glxserver_nvidia` and never negotiates
  # offload. The panel stays on i915/modesetting, which is what it was on all
  # along.
  #
  # This is a workaround for the driver bug, not a fix to it: re-test offload on
  # a later nvidia release before re-enabling `prime.offload`.
  hardware.nvidia = {
    open = true;
    nvidiaSettings = true;

    # Left ON deliberately. This only sets `nvidia-drm.modeset=1`/`fbdev=1` for
    # the kernel side and the DRM path; it does not add an nvidia device to the
    # X config. The crash was in the X PRIME handshake, not here, and the dGPU
    # already runs with these params today -- so this keeps the kernel delta of
    # the fix at zero.
    modesetting.enable = true;

    prime.offload = {
      # `inputs.nixos-hardware.nixosModules.common-gpu-nvidia` IS
      # `common/gpu/nvidia/prime.nix`, and that module sets
      # `prime.offload.enable = lib.mkOverride 990 true` (plus
      # `enableOffloadCmd`). So offload does not come from this file -- removing
      # a local `prime` block does nothing, it has to be forced off over the
      # 990 override. With it off there is no `AllowNVIDIAGPUScreens` and no
      # offload handshake in the X config.
      enable = lib.mkForce false;
      enableOffloadCmd = lib.mkForce false;
    };
  };

  hardware.nvidia-container-toolkit.enable = true;

  # Keep `nvidia` here: `hardware.nvidia.enabled` is read-only and derives from
  # this list (nvidia.nix: `default = nvidiaEnabled || cfg.datacenter.enable`),
  # so removing it would turn off the nvidia kernel module and CUDA too.
  services.xserver.videoDrivers = [ "nvidia" ];

  # ... but give the X server only the iGPU. The nvidia module wires its own
  # "Device" section into `services.xserver.drivers` whenever `nvidia` is a
  # video driver, and that section is what makes Xorg load glxserver_nvidia.
  # `mkForce` replaces the list with the iGPU-only `modesetting` entry, so the
  # generated xserver.conf has no nvidia Device section and no
  # `AllowNVIDIAGPUScreens`, while everything above stays enabled.
  services.xserver.drivers = lib.mkForce [
    {
      name = "modesetting";
      display = true;
      deviceSection = ''
        BusID "PCI:00:02:0"
      '';
    }
  ];

  # `services.xserver.videoDrivers` asserts that every entry names a driver in
  # `services.xserver.drivers`, and we just forced the nvidia entry out of that
  # list on purpose. `externallyConfiguredDrivers` is the documented escape
  # hatch: "Modules that manually configure their drivers should add said
  # drivers to this list to let this module know that the driver has been
  # configured." It only satisfies the check -- it does not re-add a Device
  # section.
  services.xserver.externallyConfiguredDrivers = lib.mkForce [ "nvidia" ];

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
