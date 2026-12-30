# Minimal NixOS-like option surface for scripts/check-nebula-edge-egress.sh.
#
# Evaluates the real nebula-cluster owner module and the edge-egress profile
# without a host, sops-nix or any secret. Only the options those two modules
# touch are declared; the cluster submodule options mirror the real ones.
{ lib }:
{
  options = {
    sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          sopsFile = lib.mkOption {
            type = lib.types.nullOr lib.types.path;
            default = null;
          };
          key = lib.mkOption {
            type = lib.types.str;
            default = "";
          };
          owner = lib.mkOption {
            type = lib.types.str;
            default = "root";
          };
          group = lib.mkOption {
            type = lib.types.str;
            default = "root";
          };
          mode = lib.mkOption {
            type = lib.types.str;
            default = "0400";
          };
          restartUnits = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
          };
          path = lib.mkOption {
            type = lib.types.str;
            default = "";
          };
        };
      });
      default = { };
    };
    sops.templates = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    sops.placeholder = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
    };
    environment.systemPackages = lib.mkOption {
      type = lib.types.listOf lib.types.anything;
      default = [ ];
    };
    networking.firewall.allowedUDPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
    };
    networking.firewall.extraCommands = lib.mkOption {
      type = lib.types.str;
      default = "";
    };
    networking.nat.internalInterfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
    };
    users.groups = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    users.users = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    systemd.services = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
    };
    assertions = lib.mkOption {
      type = lib.types.listOf lib.types.anything;
      default = [ ];
    };
  };
}
