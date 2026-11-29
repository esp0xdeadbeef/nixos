# The desktop bundle.
#
# These seven modules used to live in `library/01-general/desktop/`, reached
# through a `default.nix` whose only purpose was to list them, while this
# profile did nothing but import that list. Folded in so the desktop stack is
# defined where its profile lives; the two laptops that imported `fonts.nix`
# and the two nixos-shell hosts that imported `shell-env.nix` now name these
# files directly.
{ ... }:
{
  imports = [
    ./applet-nm.nix
    ./fonts.nix
    ./packages.nix
    ./screen-recording.nix
    ./shell-env.nix
    ./users-and-groups.nix
    ./xdg-portal.nix
  ];
}
