# Operator-approved s-gamma edge deployment target (SOPS-only, URS-85/86).
#
# The management SSH target (host/user/port/known_hosts/key reference) lives
# only in a SOPS-materialized runtime file. It is never rendered into Nix,
# docs, logs, queue state or context-agent/MCP-handlable secrets, and the
# deploy path refuses to act until the operator approval marker exists.
{ config, lib, pkgs, ... }:
let
  cfg = config.local.edgeDeployTarget;
  validate = pkgs.writeShellApplication {
    name = "validate-edge-deploy-target";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      python3 - ${lib.escapeShellArg cfg.targetSecretFile} <<'PY'
      import json, sys
      path = sys.argv[1]
      with open(path, "r", encoding="utf-8") as fh:
          data = json.load(fh)
      required = {
          "host": str,
          "user": str,
          "port": int,
          "known_hosts": str,
          "key_ref": str,
      }
      for key, typ in required.items():
          if key not in data or not isinstance(data[key], typ) or not str(data[key]).strip():
              raise SystemExit(f"edge-deploy-target: missing/invalid SOPS target field: {key}")
      if not isinstance(data.get("port"), int) or not (1 <= data["port"] <= 65535):
          raise SystemExit("edge-deploy-target: invalid port")
      for key in ("known_hosts", "key_ref"):
          if not str(data[key]).startswith("/run/secrets/"):
              raise SystemExit(f"edge-deploy-target: {key} must reference runtime SOPS material")
      print("edge-deploy-target: SOPS target schema valid")
      PY
    '';
  };
in
{
  options.local.edgeDeployTarget = {
    enable = lib.mkEnableOption "the operator-approved SOPS-only s-gamma edge deployment target";
    targetSecretFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/s-gamma-edge-ssh-target.json";
      description = "Runtime SOPS material carrying host/user/port/known_hosts/key_ref; never a repo literal.";
    };
    approvalMarker = lib.mkOption {
      type = lib.types.str;
      default = "/persist/edge-deploy/approved";
      description = "Operator approval marker required before any edge role render/switch action.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.s-gamma-edge-deploy-render = {
      description = "Operator-approved portable edge role render/switch for s-gamma (SOPS target only)";
      wantedBy = [ "multi-user.target" ];
      after = [ "sops-install-secrets.service" ];
      unitConfig.RequiresMountsFor = "/persist";
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        if [ ! -e ${lib.escapeShellArg cfg.approvalMarker} ]; then
          echo "s-gamma-edge-deploy-render: no operator approval marker; refusing edge switch" >&2
          exit 0
        fi
        if [ ! -r ${lib.escapeShellArg cfg.targetSecretFile} ] || [ ! -s ${lib.escapeShellArg cfg.targetSecretFile} ]; then
          echo "s-gamma-edge-deploy-render: SOPS edge target unreadable; failing closed" >&2
          exit 1
        fi
        ${lib.getExe validate}
        echo "s-gamma-edge-deploy-render: target validated; portable edge role already rendered in Nix closure"
      '';
    };
  };
}
