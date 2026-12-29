{ config
, lib
, ...
}:
let
  cfg = config.local.boot.tpm2;
in
{
  options.local.boot.tpm2.enable = lib.mkEnableOption "TPM2 support and the systemd TPM2 service";

  config = lib.mkIf cfg.enable {
    boot.initrd.systemd.tpm2.enable = true;
    systemd.tpm2.enable = true;
  };
}
