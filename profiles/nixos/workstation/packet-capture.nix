{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.workstation.packetCapture;
in
{
  options.local.workstation.packetCapture.enable = lib.mkEnableOption "packet capture tooling (Wireshark and tshark)";

  config = lib.mkIf cfg.enable {
    programs.wireshark.enable = true;
    environment.systemPackages = [
      pkgs.wireshark
      pkgs.tshark
    ];
  };
}
