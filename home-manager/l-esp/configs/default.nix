{ ... }:
{
  # Everything here runs unconditionally on every host that imports
  # home-manager/l-esp/home.nix. Anything machine-specific must gate itself on
  # `systemHostName`: this tree is also the source for router guests (see
  # profiles/nixos/nixos-shell-host/common.nix), where host-specific units
  # would start and fail forever.
  #
  # Imported explicitly on purpose. This used to be
  # `outputs.lib.enabledImportsRecursive ./.`, which silently imported whatever
  # happened to be on disk; `build_*`-prefixed entries were skipped as
  # "disabled". The list is now the source of truth, so removing a module is a
  # deletion rather than a rename into a magic prefix, and nothing can start
  # running here without appearing in this file.
  imports = [
    ./dropbox/packages.nix
    ./flameshot/packages.nix
    ./git/config.nix
    ./minecraft
    ./nixpkgs-allowunfree/packages.nix
    ./osee/create-x2go-profile.nix
    ./osee/start-lxc.nix
    ./osee/vm-settings-resize-guest.nix
    ./tmuxp/packages.nix
  ];
}
