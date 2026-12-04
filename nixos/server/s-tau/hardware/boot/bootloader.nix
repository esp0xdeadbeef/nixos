{ ... }:

{
  # `boot.loader.efi.canTouchEfiVariables` and the systemd initrd come from
  # profiles.nixos.boot.lanzaboote (see ../../default.nix), which sets
  # `boot.initrd.systemd.enable` only on releases that still have it -- on 26.11
  # the scripted initrd is gone and defining the option is a hard error.
}
