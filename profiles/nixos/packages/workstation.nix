{ profiles, relativeRepo, ... }:
{
  imports = [
    ./default.nix
    profiles.nixos.workstation.password-cracking
  ];
}
