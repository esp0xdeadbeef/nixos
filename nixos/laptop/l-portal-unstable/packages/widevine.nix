{ config
, lib
, nixpkgs
, pkgs
, nixos-aarch64-widevine
, ...
}:
let
  # `widevine-cdm-lacros` provides the Widevine CDM that Firefox loads through
  # MOZ_GMP_PATH (DRM video in the browser). It is not used by anything else.
  #
  # It cannot be built in a cross closure: the nixos-aarch64-widevine overlay runs
  # the upstream AsahiLinux `widevine-installer` script from installPhase, and
  # that script refuses to run unless `uname -m` is aarch64. That is true for a
  # native aarch64 build and false when the closure is compiled on an x86_64
  # builder, which is exactly what `<host>-cross-x86_64` does.
  #
  # Rather than ship a broken or bypassed installer, the variable is simply not
  # set for cross builds, so the package stays out of that closure entirely. The
  # cross variants exist to produce the kernel and the rest of the system on
  # x86_64, not to run a browser there.
  #
  # See docs/cross-build-workarounds.md.
  widevineAvailable = pkgs.stdenv.buildPlatform == pkgs.stdenv.hostPlatform;
in
{
  # nixpkgs.overlays = [ nixos-aarch64-widevine.overlays.default ];
  environment.sessionVariables = lib.optionalAttrs widevineAvailable {
    MOZ_GMP_PATH = "${pkgs.widevine-cdm-lacros}/gmp-widevinecdm/system-installed";
  };
}
