# Add your reusable NixOS modules to this directory, on their own file (https://nixos.wiki/wiki/Module).
# These should be stuff you would like to share with others, not your personal configurations.
#
# Every module in this directory must be exported here, or it is only reachable
# through a relative path and cannot be consumed as `outputs.nixosModules.<name>`.
{
  containerCrossBuild = import ./container-cross-build.nix;
  containerNetworkDefaults = import ./container-network-defaults.nix;
  containerProfile = import ./container-profile.nix;
  cudaCache = import ./cuda-cache.nix;
  localUsers = import ./local-users.nix;
  pythonPycachePrefix = import ./python-pycache-prefix.nix;
}
