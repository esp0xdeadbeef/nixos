# URS-83 offline production cluster + decoupled supply-layer contract.
#
# Production k3s nodes drop public internet egress at the host and publish a
# Cilium/default-deny-style contract manifest; pinned artifacts arrive only from
# the decoupled operator supply layer over the private overlay. Preprod/testing
# may opt out; a prod node fails closed if the SOPS supply contract is missing
# or names a public endpoint.
{ config, lib, pkgs, ... }:
let
  cfg = config.local.k3sSupply;
  supplyCheck = pkgs.writeShellApplication {
    name = "check-k3s-supply";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec python3 ${./check-k3s-supply.py} --file ${lib.escapeShellArg cfg.contractFile} --environment ${lib.escapeShellArg cfg.environment}
    '';
  };
  internalCidrs4 = [
    "10.0.0.0/8"
    "172.16.0.0/12"
    "192.168.0.0/16"
    "100.64.0.0/10"
    "127.0.0.0/8"
  ];
  internalCidrs6 = [
    "fd00::/8"
    "::1/128"
  ];
  defaultContract = pkgs.writeText "k3s-supply-${cfg.environment}.json" (builtins.toJSON {
    mode = "decoupled";
    registry = cfg.internalRegistry;
    cache = cfg.internalCache;
    supplyLayer = cfg.supplyLayer;
    endpoints = [ cfg.internalRegistry cfg.internalCache ];
    publicInternet = false;
    customerProtectedState = false;
  });
in
{
  options.local.k3sSupply = {
    enable = lib.mkEnableOption "the offline production k3s supply-layer contract";
    environment = lib.mkOption {
      type = lib.types.enum [ "prod" "preprod" "testing" ];
      default = "testing";
    };
    prodOffline = lib.mkOption {
      type = lib.types.bool;
      default = cfg.environment == "prod";
      description = "Drop public internet egress and require the decoupled overlay supply contract.";
    };
    contractFile = lib.mkOption {
      type = lib.types.str;
      default = toString defaultContract;
      description = "Decoupled supply contract; generated from internal options by default, overridable with runtime SOPS material.";
    };
    supplyLayer = lib.mkOption {
      type = lib.types.str;
      default = "s-sigma";
      description = "Operator-controlled supply/publish host outside the production cluster (URS-83).";
    };
    internalRegistry = lib.mkOption { type = lib.types.str; default = "registry.internal"; };
    internalCache = lib.mkOption { type = lib.types.str; default = "cache.internal"; };
    overlayBootstrapUdpPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      description = "UDP destination ports allowed for Nebula lighthouse bootstrap while public egress stays closed.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.environment != "prod" || cfg.prodOffline;
        message = "local.k3sSupply: production clusters must keep prodOffline = true (URS-83).";
      }
    ];

    systemd.services.k3s-supply-check = {
      description = "Validate decoupled k3s supply contract before k3s starts";
      before = [ "k3s.service" "k3s-agent.service" ];
      after = [ "sops-install-secrets.service" ];
      wants = [ "sops-install-secrets.service" ];
      path = [ pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        ${lib.getExe supplyCheck}
      '';
    };

    systemd.services.k3s.requires = lib.optional (config.services ? k3s && config.services.k3s.enable) "k3s-supply-check.service";
    systemd.services.k3s.after = lib.optional (config.services ? k3s && config.services.k3s.enable) "k3s-supply-check.service";

    services.k3s.manifests = lib.mkIf (config.services ? k3s && config.services.k3s.enable) {
      "autopersist-supply-contract.yaml".content = {
        apiVersion = "v1";
        kind = "ConfigMap";
        metadata = {
          name = "autopersist-supply-contract";
          namespace = "kube-system";
          labels = {
            "autopersist.io/environment" = cfg.environment;
            "autopersist.io/mode" = "decoupled";
          };
        };
        data = {
          mode = "decoupled";
          supplyLayer = cfg.supplyLayer;
          internalRegistry = cfg.internalRegistry;
          internalCache = cfg.internalCache;
          publicInternet = if cfg.prodOffline then "false" else "declared-nonprod";
          customerProtectedState = "false";
          prodOffline = if cfg.prodOffline then "true" else "false";
          artifactSource = "operator-supply-over-overlay";
        };
      };
    };

    # Host-level egress guard: production nodes may reach only internal/overlay
    # ranges (plus loopback and established flows). This is the host half of
    # the URS-83 boundary and does not depend on the cluster CNI being healthy.
    networking.firewall.enable = lib.mkIf cfg.prodOffline true;
    networking.firewall.extraCommands = lib.mkIf cfg.prodOffline (lib.mkAfter ''
      set -eu
      iptables -N AUTOPERSIST_OFFLINE_EGRESS 2>/dev/null || iptables -F AUTOPERSIST_OFFLINE_EGRESS
      iptables -A AUTOPERSIST_OFFLINE_EGRESS -o lo -j ACCEPT
      iptables -A AUTOPERSIST_OFFLINE_EGRESS -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
      ${lib.concatMapStringsSep "\n" (cidr: "iptables -A AUTOPERSIST_OFFLINE_EGRESS -d ${cidr} -j ACCEPT") internalCidrs4}
      ${lib.concatMapStringsSep "\n" (port: "iptables -A AUTOPERSIST_OFFLINE_EGRESS -p udp --dport ${toString port} -j ACCEPT") cfg.overlayBootstrapUdpPorts}
      iptables -A AUTOPERSIST_OFFLINE_EGRESS -j DROP
      iptables -C OUTPUT -j AUTOPERSIST_OFFLINE_EGRESS 2>/dev/null ||
        iptables -I OUTPUT 1 -j AUTOPERSIST_OFFLINE_EGRESS
      if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -N AUTOPERSIST_OFFLINE_EGRESS6 2>/dev/null || ip6tables -F AUTOPERSIST_OFFLINE_EGRESS6
        ip6tables -A AUTOPERSIST_OFFLINE_EGRESS6 -o lo -j ACCEPT
        ip6tables -A AUTOPERSIST_OFFLINE_EGRESS6 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        ${lib.concatMapStringsSep "\n" (cidr: "ip6tables -A AUTOPERSIST_OFFLINE_EGRESS6 -d ${cidr} -j ACCEPT") internalCidrs6}
        ${lib.concatMapStringsSep "\n" (port: "ip6tables -A AUTOPERSIST_OFFLINE_EGRESS6 -p udp --dport ${toString port} -j ACCEPT") cfg.overlayBootstrapUdpPorts}
        ip6tables -A AUTOPERSIST_OFFLINE_EGRESS6 -j DROP
        ip6tables -C OUTPUT -j AUTOPERSIST_OFFLINE_EGRESS6 2>/dev/null ||
          ip6tables -I OUTPUT 1 -j AUTOPERSIST_OFFLINE_EGRESS6
      fi
    '');
  };
}
