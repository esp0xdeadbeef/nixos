{ config
, lib
, ...
}:
let
  cfg = config.local.desktop.keyring;
in
{
  options.local.desktop.keyring.enable = lib.mkEnableOption "PAM integration for the GNOME keyring";

  config = lib.mkIf cfg.enable {
    security.pam.services.login.enableGnomeKeyring = true;
  };
}
