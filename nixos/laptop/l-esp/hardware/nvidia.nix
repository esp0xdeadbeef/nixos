{ config
, inputs
, pkgs
, ...
}:

{
  imports = [
    inputs.nixos-hardware.nixosModules.common-cpu-intel
    inputs.nixos-hardware.nixosModules.common-gpu-intel
    inputs.nixos-hardware.nixosModules.common-pc-laptop
    inputs.nixos-hardware.nixosModules.common-pc-laptop-ssd

  ];

  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  hardware.nvidia = {
    open = false;
    modesetting.enable = true;
    nvidiaSettings = true;

    # The 620.x driver segfaults in `glxserver_nvidia` whenever PRIME render
    # offload is configured: Xorg dies with `Segmentation fault at address 0x0`
    # immediately after `The X server supports PRIME Render Offload`, and GDM
    # drops back to the greeter. Reproduced on driver 620.73.04 against the
    # 2026-12-03 and 2026-12-05 nixpkgs on l-envil (see
    # nixos/laptop/l-envil/hardware/nvidia.nix), so it is the driver, not the
    # generated config.
    #
    # Unlike l-envil, this laptop's external monitors hang off the dGPU (both
    # Samsungs are NVIDIA DFP outputs), so Xorg cannot simply drop the nvidia
    # device: PRIME offload has to stay. Pin to the 595 branch, which is the
    # last series verified to bring the Samsungs up here (595.112.07 in
    # generation 1623); `beta` is the 595 branch in the pinned nixpkgs. Drop
    # the pin once a later driver release fixes offload.
    package = config.boot.kernelPackages.nvidiaPackages.beta;

    powerManagement.enable = true;
    powerManagement.finegrained = false;

    prime = {
      intelBusId = "PCI:00:02:0";
      nvidiaBusId = "PCI:01:00:0";

      offload = {
        enable = true;
        enableOffloadCmd = true;
      };
    };
  };

  services.ollama.package = pkgs.ollamaForHost;

}
