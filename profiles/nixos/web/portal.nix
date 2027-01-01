{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  cfg = config.profiles.web.portal;
  hostName = config.networking.hostName;
  serviceName = "${hostName}-wifi-portal";
  portalUser = "${hostName}-portal";
  portalGroup = portalUser;
  wifiSecretPath = config.sops.secrets.portal-wifi.path;
  domainSecretPath = config.sops.secrets.portal-domain.path;

  # portal.py shares the deterministic rule engine with the mail classifier;
  # ship both files side by side so the sibling import resolves at runtime.
  portalApp = pkgs.runCommandLocal "wifi-portal-app" { } ''
    mkdir -p $out
    cp ${./portal.py} $out/portal.py
    cp ${../mail/classifier/rules.py} $out/rules.py
  '';
  portalCli = pkgs.writeShellApplication {
    name = "wifi-portal";
    runtimeInputs = [ pkgs.python3 ];
    # Same runtime files as the service unit, so `wifi-portal invite ...` works
    # on the portal host without the operator repeating the paths/domain.
    text = ''
      export PORTAL_DB="''${PORTAL_DB:-${cfg.stateDir}/portal.db}"
      export PORTAL_WIFI_FILE="''${PORTAL_WIFI_FILE:-${cfg.runtimeDir}/wifi.json}"
      export PORTAL_DOMAIN_FILE="''${PORTAL_DOMAIN_FILE:-${domainSecretPath}}"
      export PORTAL_SCHEME="''${PORTAL_SCHEME:-${cfg.scheme}}"
      exec python3 ${portalApp}/portal.py "$@"
    '';
  };
in
{
  options.profiles.web.portal = {
    enable = lib.mkEnableOption "SOPS-backed WiFi re-enrollment portal with scoped invites";

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = "Loopback address the portal HTTP service binds to; put nginx in front.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8091;
      description = "Loopback HTTP port for the portal service.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/persist/srv/portal";
      description = "Persistent directory for the invite/session/audit SQLite database.";
    };

    runtimeDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/${hostName}/portal";
      description = "Runtime directory for the SOPS-derived WiFi JSON.";
    };

    scheme = lib.mkOption {
      type = lib.types.enum [ "http" "https" ];
      default = "https";
      description = "Scheme used to build the portal enrollment link from the SOPS domain.";
    };

    wifiSopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
      description = "SOPS document holding the current WiFi generations.";
    };

    portalDomainSopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/rotation-notify.yaml";
      description = "SOPS document holding the operator portal domain.";
    };

    portalDomainKey = lib.mkOption {
      type = lib.types.str;
      default = "rotation/notify/portal-domain";
      description = "SOPS key holding the portal domain; never a Nix literal.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${portalGroup} = { };
    users.users.${portalUser} = {
      isSystemUser = true;
      group = portalGroup;
      home = cfg.stateDir;
      description = "Isolated ${hostName} WiFi enrollment portal";
    };

    sops.secrets.portal-wifi = {
      sopsFile = cfg.wifiSopsFile;
      key = "";
      owner = portalUser;
      group = portalGroup;
      mode = "0400";
    };

    sops.secrets.portal-domain = {
      sopsFile = cfg.portalDomainSopsFile;
      key = cfg.portalDomainKey;
      owner = portalUser;
      group = portalGroup;
      mode = "0400";
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.runtimeDir} 0750 ${portalUser} ${portalGroup} -"
      "d ${cfg.stateDir} 0750 ${portalUser} ${portalGroup} -"
    ];

    systemd.services.${serviceName} = {
      description = "Serve SOPS-backed WiFi enrollment portal on loopback";
      after = [ "network.target" "sops-nix.service" ];
      wants = [ "sops-nix.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.coreutils
        pkgs.yq-go
        pkgs.python3
      ];
      environment = {
        PORTAL_DB = "${cfg.stateDir}/portal.db";
        PORTAL_WIFI_FILE = "${cfg.runtimeDir}/wifi.json";
        PORTAL_DOMAIN_FILE = domainSecretPath;
        PORTAL_SOPS_WIFI_FILE = wifiSecretPath;
        PORTAL_HOST = cfg.listenAddress;
        PORTAL_PORT = toString cfg.port;
        PORTAL_SCHEME = cfg.scheme;
      };
      preStart = ''
        set -euo pipefail
        umask 077
        src=${lib.escapeShellArg wifiSecretPath}
        [ -r "$src" ] || { echo "portal WiFi secret is not readable" >&2; exit 1; }
        tmp="$(mktemp ${cfg.runtimeDir}/wifi.json.XXXXXX)"
        trap 'rm -f "$tmp"' EXIT
        yq -o=json '.' "$src" > "$tmp"
        mv -f "$tmp" ${cfg.runtimeDir}/wifi.json
      '';
      serviceConfig = {
        User = portalUser;
        Group = portalGroup;
        WorkingDirectory = cfg.stateDir;
        ExecStart = "${pkgs.python3}/bin/python3 ${portalApp}/portal.py serve";
        Restart = "always";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
      };
    };

    environment.systemPackages = [ portalCli ];
  };
}
