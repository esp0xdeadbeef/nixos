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
  pkgsCuda = import pkgs.path {
    system = pkgs.stdenv.hostPlatform.system;
    config =
      {
        allowUnfree = true;
        cudaSupport = true;
      }
      // lib.optionalAttrs (cudaCapabilities != [ ]) {
        inherit cudaCapabilities;
        cudaForwardCompat = config.nixpkgs.config.cudaForwardCompat or false;
      };
  };
in
{
  environment.systemPackages = [
    pkgsCuda.hashcat
    pkgsCuda.cudaPackages.cudatoolkit
  ];
}
