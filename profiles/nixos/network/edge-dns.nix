# Dedicated per-overlay Unbound resolvers for the public edge.
#
# One process, config, cache, state directory, service user and access-control
# list per trust-zone context overlay (prod/preprod/testing). Mesh
# (100.64.0.0/24) is fleet management, not a context overlay, and gets no
# listener. Active-edge split-horizon names and cross-overlay refusals come
# from the same validated context_edge_routes table as the HTTP/SNI edge.
{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  cfg = config.local.edgeDns;
  hostName = config.networking.hostName;
  clusters = profiles.nixos.containers.k3s-clusters;
  nebulaClusters = profiles.nixos.network.nebula-clusters;
  overlays = lib.mapAttrs (_: cluster: { inherit (cluster) subnet; }) nebulaClusters;
  overlayNames = lib.attrNames overlays;
  edgeRoutesScripts = import ./edge-routes-scripts.nix { inherit pkgs; };

  clusterDns = lib.mapAttrs
    (
      name: cluster:
        {
          port = cluster.dnsEndpointPort;
          addresses = map (member: member.ip) (
            builtins.filter (member: member.name != cluster.datastoreMember) cluster.members
          );
        }
    )
    (lib.filterAttrs (name: _: builtins.elem name overlayNames) clusters);

  overlayIndex = name: lib.lists.findFirstIndex (n: n == name) 0 overlayNames;
  # Shadow mode always renders distinct loopback listeners/access-control
  # scopes, even on a host (like s-delta) that also has a live etcd/overlay
  # address configured; live mode never falls back to loopback.
  shadowAddress = name: "127.0.${toString (70 + overlayIndex name)}.10";
  shadowSubnet = name: "127.0.${toString (70 + overlayIndex name)}.0/24";
  overlayAddress = name:
    let
      etcd = config.local.etcd.${name} or null;
    in
    if cfg.shadow then shadowAddress name
    else if cfg.overlayAddresses ? ${name} then cfg.overlayAddresses.${name}
    else if etcd != null then etcd.ip
    else throw "local.edgeDns: no overlay address for ${name}; set local.edgeDns.overlayAddresses.${name}";

  listeners = lib.genAttrs overlayNames (name: {
    address = overlayAddress name;
    port = 53;
    accessControl = if cfg.shadow then shadowSubnet name else nebulaClusters.${name}.subnet;
    answerAddress = overlayAddress name;
    configPath = "/run/edge-dns/${name}/unbound.conf";
  });

  directories = lib.genAttrs overlayNames (name: {
    config = "/run/edge-dns/${name}";
    runtime = "/run/edge-dns/${name}/run";
    cache = "/var/cache/edge-dns/${name}";
    state = "/var/lib/edge-dns/${name}";
  });

  users = lib.genAttrs overlayNames (name: "edge-dns-${name}");

  spec = {
    inherit hostName overlays listeners directories users clusterDns;
    allowedUpstreams = cfg.upstreams;
    shadow = cfg.shadow;
  };
  specJson = builtins.toJSON spec;
  specFile = pkgs.writeText "edge-dns-${hostName}-spec.json" specJson;

  mkRenderService = name:
    let
      out = listeners.${name}.configPath;
      manifest = "/run/edge-dns/${name}/unbound-manifest.json";
      dirs = directories.${name};
      user = users.${name};
      unboundService = "edge-dns-unbound-${name}.service";
    in
    {
      description = "Render the dedicated ${name} overlay Unbound config from SOPS context routes";
      before = [ unboundService ];
      requiredBy = [ unboundService ];
      after = [ "sops-install-secrets.service" ];
      wants = [ "sops-install-secrets.service" ];
      path = with pkgs; [ python3 coreutils findutils gnugrep gnused ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        routes_file=${lib.escapeShellArg config.sops.secrets.edge_dns_routes.path}
        out=${lib.escapeShellArg out}
        manifest=${lib.escapeShellArg manifest}
        if [ ! -r "$routes_file" ] || [ ! -s "$routes_file" ]; then
          rm -f "$out" "$manifest"
          echo "edge-dns-${name}: context_edge_routes secret missing or empty: $routes_file" >&2
          exit 1
        fi
        install -d -m 0755 -o root -g root /run/edge-dns /var/cache/edge-dns /var/lib/edge-dns
        install -d -m 0750 -o root -g ${user} ${lib.escapeShellArg dirs.config}
        install -d -m 0750 -o ${user} -g ${user} ${lib.escapeShellArg dirs.runtime} ${lib.escapeShellArg dirs.state}
        install -d -m 0700 -o ${user} -g ${user} ${lib.escapeShellArg dirs.cache}
        if ! ${pkgs.python3}/bin/python3 ${edgeRoutesScripts}/render-edge-dns.py \
          --config ${specFile} \
          --overlay ${name} \
          --routes "$routes_file" \
          --out "$out" \
          --manifest "$manifest"; then
          rm -f "$out" "$manifest"
          echo "edge-dns-${name}: failed closed rendering Unbound config" >&2
          exit 1
        fi
        chown root:${user} "$out" "$manifest"
        chmod 0640 "$out"
        chmod 0644 "$manifest"
      '';
    };

  mkUnboundService = name:
    let
      listener = listeners.${name};
      dirs = directories.${name};
      user = users.${name};
      renderService = "edge-dns-render-${name}.service";
      nebulaService = "nebula-${name}.service";
    in
    {
      description = "Dedicated Unbound edge DNS resolver for the ${name} context overlay (${listener.address}@${toString listener.port})";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" renderService nebulaService ];
      wants = [ "sops-install-secrets.service" nebulaService ];
      requires = [ renderService ];
      bindsTo = [ nebulaService ];
      unitConfig.StartLimitIntervalSec = 0;
      path = with pkgs; [ unbound coreutils findutils gnugrep gnused ];
      serviceConfig = {
        Type = "simple";
        User = user;
        Group = user;
        Slice = "edge-context-dns.slice";
        CacheDirectory = "edge-dns/${name}";
        StateDirectory = "edge-dns/${name}";
        ExecStartPre = "${pkgs.unbound}/bin/unbound-checkconf ${listener.configPath}";
        ExecStart = "${pkgs.unbound}/bin/unbound -d -c ${listener.configPath}";
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ dirs.runtime dirs.cache dirs.state ];
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
        Restart = "on-failure";
        RestartSec = "2s";
      };
    };
in
{
  options.local.edgeDns = {
    enable = lib.mkEnableOption "the dedicated per-overlay edge Unbound resolvers";

    shadow = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Render shadow-mode loopback listeners for hermetic/standby validation only; live s-gamma deployment requires operator approval.";
    };

    runtimeSopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "SOPS document carrying context_edge_routes for this edge host.";
    };

    upstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "1.1.1.1" "9.9.9.9" ];
      description = "Allowed external DNS upstreams; empty refuses external names fail-closed.";
    };

    overlayAddresses = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Optional explicit listener/answer address per overlay; defaults to this host's etcd overlay address.";
    };

    renderSpec = lib.mkOption {
      type = lib.types.str;
      default = if cfg.enable then specJson else "";
      readOnly = true;
      description = "JSON spec handed to render-edge-dns.py (exposed for hermetic shadow-render validation).";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.runtimeSopsFile != null;
        message = "local.edgeDns.enable requires runtimeSopsFile (context_edge_routes SOPS document).";
      }
    ];

    sops.secrets.edge_dns_routes = {
      sopsFile = cfg.runtimeSopsFile;
      key = "context_edge_routes";
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = map (name: "edge-dns-render-${name}.service") overlayNames;
    };

    users.groups = lib.genAttrs (builtins.attrValues users) (_: { });
    users.users = lib.genAttrs (builtins.attrValues users) (user: {
      description = "Dedicated Unbound edge DNS resolver user ${user}";
      group = user;
      isSystemUser = true;
    });

    networking.firewall.allowedTCPPorts = [ 53 ];
    networking.firewall.allowedUDPPorts = [ 53 ];

    systemd.services = lib.concatMapAttrs
      (name: _: {
        "edge-dns-render-${name}" = mkRenderService name;
        "edge-dns-unbound-${name}" = mkUnboundService name;
      })
      overlays;
  };
}
