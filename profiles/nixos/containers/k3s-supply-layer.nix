# Operator-controlled supply/update publisher (URS-83).
#
# Runs on the operator hypervisor (not a production cluster node) and publishes
# a pinned artifact manifest over the private overlay. It holds no customer
# protected state and does not expose a public endpoint; production clusters
# consume only the internal registry/cache and this manifest.
{ config, lib, pkgs, relativeRepo, ... }:
let
  cfg = config.local.k3sSupplyLayer;
  flakeLock = relativeRepo.sourcePath "flake.lock";
in
{
  options.local.k3sSupplyLayer = {
    enable = lib.mkEnableOption "the operator-owned decoupled k3s supply layer";
    publishDir = lib.mkOption { type = lib.types.str; default = "/persist/supply"; };
    internalRegistry = lib.mkOption { type = lib.types.str; default = "registry.internal"; };
    internalCache = lib.mkOption { type = lib.types.str; default = "cache.internal"; };
    schedule = lib.mkOption { type = lib.types.str; default = "*-*-* *:15:00"; };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.local.nix.prebuild.enable or false;
        message = "local.k3sSupplyLayer requires the operator prebuild authority so production never fetches from the public internet.";
      }
    ];

    systemd.services.k3s-supply-publish = {
      description = "Publish pinned k3s supply manifest over the overlay (no customer state)";
      after = [ "local-fs.target" ];
      unitConfig.RequiresMountsFor = [ "/persist" ];
      path = [ pkgs.coreutils pkgs.jq ];
      serviceConfig = {
        Type = "oneshot";
        UMask = "0027";
      };
      script = ''
        set -euo pipefail
        dir=${lib.escapeShellArg cfg.publishDir}
        install -d -m 0755 "$dir"
        lock=${flakeLock}
        rev=$(jq -r '.nodes.nixpkgs.locked.rev // "unknown"' "$lock")
        tmp=$(mktemp "$dir/.manifest.XXXXXX")
        trap 'rm -f "$tmp"' EXIT
        jq -n \
          --arg mode "decoupled" \
          --arg supplyLayer ${lib.escapeShellArg config.networking.hostName} \
          --arg registry ${lib.escapeShellArg cfg.internalRegistry} \
          --arg cache ${lib.escapeShellArg cfg.internalCache} \
          --arg rev "$rev" \
          --arg sourceRevision ${lib.escapeShellArg (config.system.configurationRevision or "uncommitted")} \
          '{mode: $mode, supplyLayer: $supplyLayer, registry: $registry, cache: $cache,
            pinnedInputs: {nixpkgs: $rev}, sourceRevision: $sourceRevision,
            publicInternetRequired: false, customerProtectedState: false,
            artifactTransport: "overlay-only", publishedAt: (now | todate)}' > "$tmp"
        mv -f "$tmp" "$dir/k3s-supply-manifest.json"
        echo "k3s-supply-publish: published pinned manifest (no secrets)"
      '';
    };

    systemd.timers.k3s-supply-publish = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };
  };
}
