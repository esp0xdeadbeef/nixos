# Locale, timezone and the interactive tmux configuration.
#
# These three modules used to live in `library/01-general/` (`system/locale.nix`,
# `terminals/tmux/settings.nix`, `time/timezone.nix`) and this profile listed
# their paths. They are now siblings and imported relatively, so the system
# profile owns the system basics rather than pointing at a library for them.
{ ... }:
{
  nix.settings = {
    accept-flake-config = true;
  };

  imports = [
    ./locale.nix
    ./timezone.nix
    ./tmux.nix
  ];
}
