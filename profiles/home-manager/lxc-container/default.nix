{ ... }:
{
  imports = [
    ./create-x2go-profile.nix
    ./start-lxc.nix
    ./vm-settings-resize-guest.nix
  ];
}
