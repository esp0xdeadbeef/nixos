{ config
, lib
, nixpkgs
, pkgs
, nixos-aarch64-widevine
, ...
}:
let
  # Same contract as l-portal-unstable: widevine-cdm-lacros is native-only (its
  # installPhase runs the Asahi widevine-installer, which refuses unless
  # `uname -m` is aarch64). Keep it out of `<host>-cross-x86_64` closures so the
  # cross build on an x86_64 builder does not fail on it. See
  # docs/cross-build-workarounds.md.
  widevineAvailable = pkgs.stdenv.buildPlatform == pkgs.stdenv.hostPlatform;
in
{
  # nixpkgs.overlays = [ nixos-aarch64-widevine.overlays.default ];
  environment.sessionVariables = lib.optionalAttrs widevineAvailable {
    MOZ_GMP_PATH = "${pkgs.widevine-cdm-lacros}/gmp-widevinecdm/system-installed";
  };
}
