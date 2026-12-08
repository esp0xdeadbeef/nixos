{ lib, ... }:

{
  hardware.graphics.enable = true;

  services.supergfxd.enable = true;

  # GPU arrangement on this host:
  #
  #   * the internal panel (eDP) is wired to the Intel iGPU and i915 owns it --
  #     the dGPU exposes no connectors at all;
  #   * the dGPU (RTX 4070 Laptop) is compute-only: CUDA, ollama, container CDI.
  #
  # PRIME render offload must stay OFF. With it configured, Xorg aborts during
  # startup, before any window manager is exec'd:
  #
  #   (II) NVIDIA: The X server supports PRIME Render Offload.
  #   (EE) Segmentation fault at address 0x0
  #   (EE) Caught signal 11 (Segmentation fault). Server aborting
  #
  # GDM then logs `GdmDisplay: Session never registered, failing` and drops back
  # to the greeter, which looks like the window manager crashing. Verified on
  # demand by starting the X server against the generated config: it dies within
  # a second. Reproduced on driver 620.73.04 against both the 2026-12-03 and the
  # 2026-12-05 nixpkgs -- they generate the offload sections differently
  # (`GPUDevice` inside the Screen section vs. a bare `AllowNVIDIAGPUScreens`)
  # and both die in `glxserver_nvidia`, so it is the driver, not the config. The
  # same X server with an iGPU-only config stays up. Re-test on a later driver
  # release before re-enabling `prime.offload`.
  #
  # `nvidia` stays in `services.xserver.videoDrivers` on purpose: that is what
  # `hardware.nvidia.enabled` derives from (read-only), and it gates the kernel
  # module, `nvidia_uvm`, the nouveau blacklist, the EGL/GL userland, the
  # firmware and the CDI spec -- i.e. everything CUDA needs. Removing it there
  # would silently reduce the dGPU to an unused PCI device.
  #
  # Note that `inputs.nixos-hardware.nixosModules.common-gpu-nvidia` is NOT
  # imported here. That module is `common/gpu/nvidia/prime.nix`, which sets
  # `prime.offload.enable` via `lib.mkOverride 990 true`; importing it means the
  # offload that breaks this host is switched on by an input rather than by
  # anything in this file, and turning it back off needs a `mkForce` here.
  hardware.nvidia = {
    open = true;
    nvidiaSettings = true;

    # Keeps `nvidia-drm.modeset=1`/`fbdev=1` for the DRM path, which supergfxd
    # and the driver daemons expect. It does not add anything to the X config.
    modesetting.enable = true;

    # No `prime` block: offload is broken on this driver, see above.
  };

  hardware.nvidia-container-toolkit.enable = true;

  services.xserver.videoDrivers = [ "nvidia" ];

  # X itself gets the iGPU only. For every entry in `videoDrivers` the NVIDIA
  # module appends a Device section to `services.xserver.drivers`, and that
  # section is what makes Xorg load `glxserver_nvidia`; replacing the list keeps
  # the device out of the server while `hardware.nvidia` stays enabled. The
  # panel was already on i915/modesetting, so this is the arrangement the
  # hardware actually has.
  services.xserver.drivers = lib.mkForce [
    {
      name = "modesetting";
      display = true;
      deviceSection = ''
        BusID "PCI:00:02:0"
      '';
    }
  ];

  # `videoDrivers` is asserted to name a driver from `services.xserver.drivers`;
  # nvidia was just removed from that list deliberately, so declare it as
  # externally configured (the documented way to satisfy the check without
  # generating a Device section). A plain definition is enough -- the option is a
  # list with an empty default, so it appends.
  services.xserver.externallyConfiguredDrivers = [ "nvidia" ];

  # Regular Docker
  virtualisation.docker.daemon.settings.features.cdi = true;
  # Rootless
  virtualisation.docker.rootless.daemon.settings.features.cdi = true;
}
