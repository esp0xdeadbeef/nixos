{ config
, lib
, pkgs
, relativeRepo ? null
, systemHostName ? ""
, ...
}:
let
  cfg = config.local.piModels;
  sourceModule =
    path:
    if relativeRepo != null then
      relativeRepo.sourceModule path
    else
      ../../. + "/${path}";
  inventory = import ./ollama-inventory.nix;
  manifest = builtins.fromJSON (builtins.readFile (sourceModule "ssh-keys/manifest.json"));
  baseDocument = builtins.fromJSON (builtins.readFile ./pi-models.json);

  endpointFor =
    name: host:
    let
      identity = manifest.identities.${host.identity} or { };
      target = identity.sshTarget or host.identity;
    in
    if name == systemHostName then
      {
        id = name;
        transport = "local";
        baseUrl = "http://localhost:${toString host.port}";
      }
    else
      {
        id = name;
        transport = "ssh";
        ssh = target;
        remoteUrl = "http://localhost:${toString host.port}";
      };

  defaultEndpoints = lib.mapAttrsToList endpointFor inventory;

  configData = {
    out = "${config.home.homeDirectory}/.pi/agent/models.json";
    base = baseDocument;
    contributions = cfg.staticProviders;
    xfield = lib.optionalAttrs cfg.xfield.enable {
      enable = true;
      script = toString cfg.xfield.script;
      keyFile = cfg.xfield.keyFile;
    };
    ollama = {
      enable = cfg.ollama.enable;
      endpoints = cfg.ollama.endpoints;
      localFactsPath = cfg.ollama.localFactsPath;
      runtimeFactsPath = cfg.ollama.runtimeFactsPath;
      forwardsPath = cfg.ollama.forwardsPath;
      timeoutSeconds = cfg.ollama.timeoutSeconds;
      defaultContextWindow = cfg.ollama.defaultContextWindow;
      sshCommand = cfg.ollama.sshCommand;
      remoteCurl = cfg.ollama.remoteCurl;
    };
  };

  configFile = pkgs.writeText "pi-models-config.json" (builtins.toJSON configData);
  renderCommand = pkgs.writeShellScript "pi-models-render" ''
    exec ${lib.getExe pkgs.python3} ${./pi-models.py} --config ${lib.escapeShellArg configFile}
  '';
  refreshCommand = pkgs.writeShellScriptBin "pi-models-refresh" ''
    systemctl=${lib.getExe' pkgs.systemd "systemctl"}
    id=${lib.getExe' pkgs.coreutils "id"}
    runtime_dir="''${XDG_RUNTIME_DIR:-/run/user/$($id -u)}"
    if [ "''${1:-}" != "--direct" ] \
      && XDG_RUNTIME_DIR="$runtime_dir" "$systemctl" --user show-environment >/dev/null 2>&1; then
      exec env XDG_RUNTIME_DIR="$runtime_dir" "$systemctl" --user start pi-models-refresh.service
    fi
    exec ${renderCommand}
  '';
in
{
  options.local.piModels = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Render pi models.json and keep it refreshed from static and live providers.";
    };
    staticProviders = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = "Provider id -> static provider contribution merged into models.json.";
    };
    xfield = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Run the optional XField provider discovery contribution.";
      };
      script = lib.mkOption {
        type = lib.types.path;
        default = ./xfield-models.py;
        description = "XField discovery script path.";
      };
      keyFile = lib.mkOption {
        type = lib.types.str;
        default = "${config.home.homeDirectory}/.config/sops-nix/secrets/xfield-api";
        description = "Optional runtime file supplying XFIELD_API_KEY.";
      };
    };
    ollama = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Discover Ollama models from inventory, runtime facts and local forwards.";
      };
      endpoints = lib.mkOption {
        type = lib.types.listOf (lib.types.attrsOf lib.types.anything);
        default = defaultEndpoints;
        description = "Configured Ollama endpoints/transports.";
      };
      localFactsPath = lib.mkOption {
        type = lib.types.str;
        default = "/etc/pi-models/ollama-local.json";
        description = "Runtime local Ollama endpoint fact written by ollama-base.";
      };
      runtimeFactsPath = lib.mkOption {
        type = lib.types.str;
        default = "${config.home.homeDirectory}/.pi/agent/ollama-endpoints.json";
        description = "Optional runtime endpoint list (add/remove/override hosts).";
      };
      forwardsPath = lib.mkOption {
        type = lib.types.str;
        default = "${config.home.homeDirectory}/.pi/agent/ollama-forwards.json";
        description = "Optional runtime list of local forward endpoints (e.g. ssh -L tunnels).";
      };
      timeoutSeconds = lib.mkOption {
        type = lib.types.float;
        default = 2.0;
        description = "Per-request probe timeout in seconds.";
      };
      defaultContextWindow = lib.mkOption {
        type = lib.types.int;
        default = 32768;
        description = "Fallback context window when Ollama metadata lacks one.";
      };
      sshCommand = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "ssh" ];
        description = "SSH command prefix used for ssh-transport endpoints.";
      };
      remoteCurl = lib.mkOption {
        type = lib.types.str;
        default = "/run/current-system/sw/bin/curl";
        description = "Curl path on SSH-probed hosts.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    home.activation.renderPiModels = lib.hm.dag.entryAfter [ "sops-nix" "writeBoundary" ] ''
      ${renderCommand}
    '';

    home.packages = [ refreshCommand ];

    systemd.user.services.pi-models-refresh = {
      Unit.Description = "Refresh pi models.json (static contributions + live Ollama/XField discovery)";
      Service = {
        Type = "oneshot";
        ExecStart = "${renderCommand}";
      };
    };
    systemd.user.timers.pi-models-refresh = {
      Unit.Description = "Periodically refresh pi models.json";
      Timer = {
        OnBootSec = "2min";
        OnUnitActiveSec = "6h";
        Persistent = true;
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
