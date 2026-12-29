{ pkgs, ... }:
{
  imports = [
    #./waydroid.nix
    ./emulator.nix
  ];
}
