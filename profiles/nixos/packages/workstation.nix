{ profiles, relativeRepo, ... }:
{
  imports = [
    (relativeRepo.module "library/01-general/packages/default.nix")
    profiles.nixos.workstation.password-cracking
  ];
}
