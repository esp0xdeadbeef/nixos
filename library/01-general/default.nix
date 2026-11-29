{ relativeRepo
, pkgs
, profiles
, ...
}:
{
  imports = [
    profiles.nixos.nixpkgs.allow-unfree
    profiles.nixos.core
    profiles.nixos.shell.zsh-prompt

    (relativeRepo.module "modules/nixos/cuda-cache.nix")
    (relativeRepo.module "modules/nixos/local-users.nix")

    ./security
    ./secrets/import-secrets.nix
    ./system/locale.nix
    ./terminals/tmux/settings.nix
    ./time/timezone.nix
    ./virtualization-as-host/general.nix
    ./virtualization-as-host/libvirt.nix
    ./virtualization-as-host/podman.nix
    ./virtualization-as-host/lxc.nix
  ];
}
