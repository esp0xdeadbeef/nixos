# Context-segmented k3s platform (FS-990/FS-991).
#
# Consumes only the normalized realization produced by
# library/10-vms/nixos-shell-vm/context-realization-producer.nix and renders
# per-context namespace/RBAC/quota/PSA/scoped-secret/ingress/PVC/backup plus
# Multus/Cilium default-deny/Kyverno/Capsule manifests. Raw intent/inventory are
# never passed to the renderer.
{ config, lib, pkgs, relativeRepo, ... }:
let
  cfg = config.local.k3sContexts;
  producer = import (relativeRepo.module "library/10-vms/nixos-shell-vm/context-realization-producer.nix") { inherit lib; };
  renderer = import ./k3s-context-renderer.nix { inherit lib; };

  resolveIntent = path:
    let raw = import path;
    in if raw ? esp0xdeadbeef then
      if raw.esp0xdeadbeef ? ${cfg.site} then raw.esp0xdeadbeef.${cfg.site}
      else throw "local.k3sContexts: intent ${toString path} has no site '${cfg.site}'"
    else raw;

  defaultIntentPath =
    if cfg.site == "neon" then relativeRepo.sourceModule "prod-network/testing/intent-neon.nix"
    else relativeRepo.sourceModule "prod-network/testing/intent-cobalt.nix";
  defaultInventoryPath =
    if cfg.site == "neon" then relativeRepo.sourceModule "prod-network/testing/inventory-neon.nix"
    else relativeRepo.sourceModule "prod-network/testing/inventory-cobalt.nix";
  defaultInventoryHost =
    if cfg.site == "neon" then "s-router-neon-new" else "s-router-cobalt-new";

  resolvedRealization =
    if cfg.realization != null then cfg.realization
    else
      let
        intentPath = if cfg.source.intentPath != null then cfg.source.intentPath else defaultIntentPath;
        inventoryPath = if cfg.source.inventoryPath != null then cfg.source.inventoryPath else defaultInventoryPath;
        inventoryRaw = import inventoryPath;
        inventory = if builtins.isFunction inventoryRaw then inventoryRaw { hostName = cfg.source.inventoryHost; } else inventoryRaw;
      in
      producer.produce {
        site = cfg.site;
        intent = resolveIntent intentPath;
        inventory = inventory;
        clientContexts = cfg.clientContexts;
        environment = cfg.environment;
      };

  rendered = renderer.render {
    realization = resolvedRealization;
    environment = cfg.environment;
    site = cfg.site;
  };

  manifestBundle = pkgs.writeText "k3s-context-manifests.json" (builtins.toJSON rendered.manifests);
  materializer = pkgs.writeShellApplication {
    name = "render-context-manifests";
    runtimeInputs = [ pkgs.python3 pkgs.coreutils ];
    text = ''
      exec python3 ${./render-context-manifests.py} \
        --bundle ${manifestBundle} \
        --domains ${lib.escapeShellArg cfg.domainSecretFile} \
        --out ${lib.escapeShellArg cfg.manifestsDir} \
        --environment ${lib.escapeShellArg cfg.environment} \
        --site ${lib.escapeShellArg cfg.site} \
        --allowlist ${lib.escapeShellArg cfg.egressAllowlistFile}
    '';
  };
in
{
  options.local.k3sContexts = {
    enable = lib.mkEnableOption "the context-segmented k3s platform";

    environment = lib.mkOption {
      type = lib.types.enum [ "prod" "preprod" "testing" ];
      default = "testing";
      description = "Environment trust zone; contexts, secrets, domains and backups are separated per environment.";
    };

    site = lib.mkOption {
      type = lib.types.enum [ "neon" "cobalt" ];
      default = "neon";
      description = "Site model whose normalized context realization is consumed.";
    };

    realization = lib.mkOption {
      type = lib.types.nullOr lib.types.attrs;
      default = null;
      description = "Pre-normalized context realization artifact; when null the producer resolves source paths.";
    };

    resolvedRealization = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "The normalized realization consumed by the renderer (eval/diagnostic surface).";
    };

    renderedSummary = lib.mkOption {
      type = lib.types.attrs;
      default = { };
    };

    source = {
      intentPath = lib.mkOption { type = lib.types.nullOr lib.types.path; default = null; };
      inventoryPath = lib.mkOption { type = lib.types.nullOr lib.types.path; default = null; };
      inventoryHost = lib.mkOption { type = lib.types.str; default = defaultInventoryHost; };
    };

    clientContexts = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Dynamic client sandbox contexts from the project/client DB (id + projectId; flat names rejected).";
    };

    manifestsDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/rancher/k3s/server/manifests/contexts";
    };

    domainSecretFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/context-domains.json";
      description = "Runtime SOPS-materialized JSON map of context -> domain; never a repo literal.";
    };

    backupSecretFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/context-backup.json";
      description = "Runtime SOPS-materialized backup target/credentials reference; fail-closed if unreadable.";
    };

    egressAllowlistFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/context-egress-allowlist.json";
      description = "Runtime SOPS-materialized fail-closed egress allowlist (prod: only internal/supply/overlay targets).";
    };
  };

  config = lib.mkIf cfg.enable {
    local.k3sContexts.resolvedRealization = resolvedRealization;
    local.k3sContexts.renderedSummary = rendered.summary;

    assertions = [
      {
        assertion = resolvedRealization.schemaRevision or "" == "gamp-workload-context-realization/v1";
        message = "local.k3sContexts requires normalized realization schema gamp-workload-context-realization/v1.";
      }
      {
        assertion = (resolvedRealization.policies.defaultDeny or false) == true;
        message = "local.k3sContexts requires Cilium/default-deny policy in the normalized realization.";
      }
    ];

    # Fail-closed preflight: SOPS domain/backup material and provenance must be
    # readable before k3s applies any context manifest.
    systemd.services.k3s-context-manifests = {
      description = "Materialize context-segmented k3s manifests from normalized realization + SOPS domains";
      wantedBy = [ "multi-user.target" ];
      before = [ "k3s.service" ];
      unitConfig.RequiresMountsFor = "/persist";
      after = [ "sops-install-secrets.service" ];
      wants = [ "sops-install-secrets.service" ];
      path = [ pkgs.python3 pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        domain_file=${lib.escapeShellArg cfg.domainSecretFile}
        backup_file=${lib.escapeShellArg cfg.backupSecretFile}
        if [ ! -r "$domain_file" ] || [ ! -s "$domain_file" ]; then
          echo "k3s-context-manifests: context domain SOPS material unreadable: $domain_file" >&2
          exit 1
        fi
        if [ ! -r "$backup_file" ] || [ ! -s "$backup_file" ]; then
          echo "k3s-context-manifests: context backup SOPS material unreadable: $backup_file" >&2
          exit 1
        fi
        allow_file=${lib.escapeShellArg cfg.egressAllowlistFile}
        if [ ! -r "$allow_file" ] || [ ! -s "$allow_file" ]; then
          echo "k3s-context-manifests: egress allowlist SOPS material unreadable: $allow_file" >&2
          exit 1
        fi
        ${lib.getExe materializer}
      '';
    };
  };
}
