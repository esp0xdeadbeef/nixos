# GPU hashcat, built against CUDA.
#
# Folded from `library/01-general/password-cracking/`, which was a `default.nix`
# that only imported `hashcat.nix`. It is a profile rather than a library entry
# because it configures one thing that a host either wants or does not: a second
# nixpkgs instance with `cudaSupport` on, solely to get a CUDA-linked hashcat.
#
# This deliberately instantiates `pkgs.path` a second time instead of using the
# host's `pkgs`: turning `cudaSupport` on for the whole host would rebuild
# everything the host gets from cache. The CUDA capability list is forwarded from
# the host so a Pascal-era GPU still gets code built for its architecture.
{ config
, lib
, pkgs
, ...
}:

let
  cudaCapabilities = config.nixpkgs.config.cudaCapabilities or [ ];

  # CUDA 13 dropped Pascal (compute capability 6.x) and its backendStdenv
  # asserts on those capabilities, so this second instance must not be handed a
  # pre-Volta capability together with the default 13.x toolkit -- that is an
  # evaluation error, which takes down the whole host, not just hashcat. Pass
  # the capability only to a toolkit that supports it, and fall back to the 12.x
  # line (still shipped in 26.11) when the host asked for Pascal.
  pascalCudaCapabilities = [ "3.5" "5.0" "6.0" "6.1" "6.2" "7.0" ];
  needsLegacyCuda =
    (lib.intersectLists cudaCapabilities pascalCudaCapabilities) != [ ];

  pkgsCuda = import pkgs.path {
    system = pkgs.stdenv.hostPlatform.system;
    config =
      {
        allowUnfree = true;
        cudaSupport = true;
      }
      // lib.optionalAttrs (cudaCapabilities != [ ] && !needsLegacyCuda) {
        inherit cudaCapabilities;
        cudaForwardCompat = config.nixpkgs.config.cudaForwardCompat or false;
      };
    overlays = [
      # `pkgs.path` is a fresh instantiation without the flake's overlays, so
      # the host's `cudaPackages` override does not reach it.
      (final: prev: {
        cudaPackages =
          if needsLegacyCuda then final.cudaPackages_12 else prev.cudaPackages;
      })
    ];
  };
in
{
  environment.systemPackages = [
    pkgsCuda.hashcat
    pkgsCuda.cudaPackages.cudatoolkit
  ];
}
