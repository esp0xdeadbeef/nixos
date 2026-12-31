{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.profiles.web.taxShare;
  hostName = config.networking.hostName;
  serviceName = "${hostName}-tax-share";
  shareUser = "${hostName}-tax-share";
  shareGroup = shareUser;
  # SOPS-materialized runtime files. The business root domain and the central
  # Authentik authority are derived at runtime from the SOPS context domain
  # map; nothing is a repo literal. `tax-portal-share.yaml` is flattened to a
  # tmpfs JSON file at activation (never persisted, mode 0400).
  shareSopsPath = config.sops.secrets.tax-portal-share.path;
  domainFile = cfg.domainSecretFile;
  authorityFile = cfg.authoritySecretFile;
  runtimeSecret = "${cfg.runtimeDir}/tax-portal-share.json";
  nginxInclude = "${cfg.runtimeDir}/tax-share-nginx.conf";
  oidcMeta = "${cfg.runtimeDir}/tax-share-oidc.json";
  shareApp = pkgs.runCommandLocal "tax-share-app" { } ''
    mkdir -p $out
    cp ${./tax-share.py} $out/tax-share.py
  '';
  shareCli = pkgs.writeShellApplication {
    name = "tax-share";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      export TAX_SHARE_STATE_DIR="''${TAX_SHARE_STATE_DIR:-${cfg.stateDir}}"
      export TAX_SHARE_DB="''${TAX_SHARE_DB:-${cfg.stateDir}/share.db}"
      export TAX_SHARE_SECRET_FILE="''${TAX_SHARE_SECRET_FILE:-${runtimeSecret}}"
      export TAX_SHARE_DOMAIN_FILE="''${TAX_SHARE_DOMAIN_FILE:-${domainFile}}"
      export TAX_SHARE_AUTHORITY_FILE="''${TAX_SHARE_AUTHORITY_FILE:-${authorityFile}}"
      export TAX_SHARE_DOCS_DIR="''${TAX_SHARE_DOCS_DIR:-${cfg.stateDir}/documents}"
      export TAX_SHARE_INBOX_DIR="''${TAX_SHARE_INBOX_DIR:-${cfg.stateDir}/inbox}"
      export TAX_SHARE_AUDIT_FILE="''${TAX_SHARE_AUDIT_FILE:-${cfg.stateDir}/audit.jsonl}"
      export TAX_SHARE_SCHEME="''${TAX_SHARE_SCHEME:-${cfg.scheme}}"
      export TAX_SHARE_HOST="''${TAX_SHARE_HOST:-${cfg.listenAddress}}"
      export TAX_SHARE_PORT="''${TAX_SHARE_PORT:-${toString cfg.port}}"
      exec python3 ${shareApp}/tax-share.py "$@"
    '';
  };
in
{
  options.profiles.web.taxShare = {
    enable = lib.mkEnableOption "SOPS-backed scoped tax-document share/PSK service";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Loopback address the share HTTP service binds to; nginx is in front.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8092;
      description = "Loopback HTTP port for the share service.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/srv/tax-share";
      description = "Persistent state directory for the share DB, documents, inbox and JSONL audit.";
    };

    runtimeDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/${hostName}/tax-share";
      description = "tmpfs runtime directory for the flattened SOPS secret and rendered nginx routes.";
    };

    scheme = lib.mkOption {
      type = lib.types.enum [ "http" "https" ];
      default = "https";
      description = "Scheme used to build the exchange link from the SOPS business domain.";
    };

    shareSopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/tax-portal-share.yaml";
      description = "SOPS document holding the share PSK generations, share code and business/accountant OIDC clients.";
    };

    domainSecretFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/context-domains.json";
      description = "SOPS-materialized context domain map; `business` resolves the business service host.";
    };

    authoritySecretFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/secrets/context-authority.json";
      description = "SOPS-materialized central Authentik authority base domain (auth.<base>); falls back to the business context base.";
    };

    nginx = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Also route the business service host `/share/` through nginx from a runtime-rendered include.";
      };
      listenAddress = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1";
        description = "Address the rendered `/share/` nginx server listens on (loopback keeps k3s Traefik on 80/443 free).";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8444;
        description = "TLS port of the rendered `/share/` nginx virtual host.";
      };
      certificate = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/acme/ingress/fullchain.pem";
        description = "TLS certificate path for the rendered `/share/` nginx virtual host.";
      };
      certificateKey = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/acme/ingress/key.pem";
        description = "TLS key path for the rendered `/share/` nginx virtual host.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${shareGroup} = { };
    users.users.${shareUser} = {
      isSystemUser = true;
      group = shareGroup;
      home = cfg.stateDir;
      description = "Isolated ${hostName} tax-document share service";
    };

    sops.secrets.tax-portal-share = {
      sopsFile = cfg.shareSopsFile;
      key = "";
      owner = shareUser;
      group = shareGroup;
      mode = "0400";
      restartUnits = [ "${serviceName}.service" ];
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 ${shareUser} ${shareGroup} -"
      "d ${cfg.runtimeDir} 0750 ${shareUser} ${shareGroup} -"
    ];

    # Flatten the SOPS YAML into a tmpfs JSON map (never persisted, mode 0400)
    # and render the runtime nginx `/share/` route + OIDC client metadata from
    # the SOPS business domain and central Authentik authority. Fail closed.
    systemd.services."${serviceName}-render" = {
      description = "Render tax-share runtime config and nginx routes from SOPS";
      before = [ "${serviceName}.service" "nginx.service" ];
      wantedBy = [ "${serviceName}.service" ];
      after = [ "sops-install-secrets.service" ];
      wants = [ "sops-install-secrets.service" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.yq-go
        pkgs.jq
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        UMask = "0077";
      };
      script = ''
        set -euo pipefail
        src=${lib.escapeShellArg shareSopsPath}
        if [ ! -r "$src" ] || [ ! -s "$src" ]; then
          echo "tax-share-render: SOPS tax-portal-share document is not readable" >&2
          exit 1
        fi
        tmp="$(mktemp ${cfg.runtimeDir}/tax-portal-share.json.XXXXXX)"
        trap 'rm -f "$tmp"' EXIT
        yq -o=json '.' "$src" > "$tmp"
        chmod 0400 "$tmp"
        mv -f "$tmp" ${lib.escapeShellArg runtimeSecret}

        domain_file=${lib.escapeShellArg domainFile}
        authority_file=${lib.escapeShellArg authorityFile}
        if [ ! -r "$domain_file" ] || [ ! -s "$domain_file" ]; then
          echo "tax-share-render: SOPS context domain map is not readable: $domain_file" >&2
          exit 1
        fi
        business="$(jq -r '.business // ""' "$domain_file" | tr 'A-Z' 'a-z' | sed 's/\.$//')"
        case "$business" in
          *[A-Za-z0-9].* ) ;;
          *) echo "tax-share-render: business context domain missing/invalid in SOPS material" >&2; exit 1 ;;
        esac
        host="tax-portal.$business"
        authority=""
        if [ -r "$authority_file" ] && [ -s "$authority_file" ]; then
          authority="$(jq -r '.authority // ""' "$authority_file" | tr 'A-Z' 'a-z' | sed 's/\.$//')"
        fi
        if [ -z "$authority" ]; then
          authority="''${business#business.}"
        fi
        if [ -z "$authority" ] || [ "$authority" = "$business" ]; then
          echo "tax-share-render: central Authentik authority could not be derived from SOPS material" >&2
          exit 1
        fi
        issuer="https://auth.$authority/application/o/tax-portal-business/"
        redirect_uri="https://$host/share/oidc/callback"
        client_id="tax-portal-business"
        # Business/accountant OIDC context metadata (never a secret value).
        tmp="$(mktemp ${cfg.runtimeDir}/tax-share-oidc.json.XXXXXX)"
        trap 'rm -f "$tmp"' EXIT
        jq -n --arg issuer "$issuer" --arg client_id "$client_id" --arg redirect_uri "$redirect_uri" \
          --arg host "$host" --arg authority "$authority" \
          '{context:"business", issuer:$issuer, client_id:$client_id, redirect_uri:$redirect_uri, host:$host, authority:$authority, groups:["tax-portal-owner","tax-portal-accountant"], role_field:"groups"}' \
          > "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" ${lib.escapeShellArg oidcMeta}

        tmp="$(mktemp ${cfg.runtimeDir}/tax-share-nginx.conf.XXXXXX)"
        trap 'rm -f "$tmp"' EXIT
        cat > "$tmp" <<EOF
        # Rendered at runtime from SOPS (business host + Authentik authority).
        server {
          listen ${cfg.nginx.listenAddress}:${toString cfg.nginx.port} ssl;
          server_name $host;
          ssl_certificate ${cfg.nginx.certificate};
          ssl_certificate_key ${cfg.nginx.certificateKey};
          location ^~ /share/ {
            proxy_pass http://${cfg.listenAddress}:${toString cfg.port};
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
            proxy_connect_timeout 5s;
            proxy_read_timeout 30s;
          }
          location / {
            return 404;
          }
        }
        EOF
        chmod 0644 "$tmp"
        mv -f "$tmp" ${lib.escapeShellArg nginxInclude}
      '';
    };

    systemd.services.${serviceName} = {
      description = "Serve SOPS-backed tax-document share/PSK service on loopback";
      after = [ "network.target" "sops-nix.service" "${serviceName}-render.service" ];
      wants = [ "sops-nix.service" "${serviceName}-render.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.coreutils
        pkgs.python3
      ];
      environment = {
        TAX_SHARE_STATE_DIR = cfg.stateDir;
        TAX_SHARE_DB = "${cfg.stateDir}/share.db";
        TAX_SHARE_SECRET_FILE = runtimeSecret;
        TAX_SHARE_DOMAIN_FILE = domainFile;
        TAX_SHARE_AUTHORITY_FILE = authorityFile;
        TAX_SHARE_DOCS_DIR = "${cfg.stateDir}/documents";
        TAX_SHARE_INBOX_DIR = "${cfg.stateDir}/inbox";
        TAX_SHARE_AUDIT_FILE = "${cfg.stateDir}/audit.jsonl";
        TAX_SHARE_SCHEME = cfg.scheme;
        TAX_SHARE_HOST = cfg.listenAddress;
        TAX_SHARE_PORT = toString cfg.port;
      };
      serviceConfig = {
        User = shareUser;
        Group = shareGroup;
        WorkingDirectory = cfg.stateDir;
        ExecStart = "${pkgs.python3}/bin/python3 ${shareApp}/tax-share.py serve";
        Restart = "always";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ cfg.stateDir cfg.runtimeDir ];
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictRealtime = true;
        SystemCallArchitectures = "native";
      };
    };

    services.nginx = lib.mkIf cfg.nginx.enable {
      enable = lib.mkDefault true;
      appendHttpConfig = ''
        include ${nginxInclude};
      '';
    };

    environment.systemPackages = [ shareCli ];
  };
}
