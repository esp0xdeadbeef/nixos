{ config
, lib
, options
, pkgs
, relativeRepo
, ...
}:

let
  cfg = config.local.network.private;
  # `networking.hostName` is the machine's own name and is what this module's
  # defaults key off. It is NOT necessarily the SOPS file name -- see
  # sopsFilePath below.
  hostName = config.networking.hostName;
  # Resolve the SOPS file holding this host's private Wi-Fi secrets.
  #
  # Preference order:
  #   1. `local.network.private.sopsFile`, when a host sets it explicitly (a
  #      host whose Wi-Fi secrets live outside its default SOPS file).
  #   2. `config.sops.defaultSopsFile`, the authoritative host SOPS file.
  #      Deriving the path from `networking.hostName` instead (as this module
  #      used to) is wrong for a variant host that is the same machine under a
  #      different flake attribute: l-portal-unstable derived a
  #      `l-portal-unstable-default.yaml` that does not exist, yielding an
  #      empty key set and therefore no Wi-Fi profiles at all.
  #   3. Nothing: hosts that do not use private Wi-Fi (e.g. s-nodus). The key
  #      set is then empty, which is correct -- `hasWifiProfiles` is false and
  #      this module stays inert.
  #
  # `config.sops.defaultSopsFile` has NO default in sops-nix (it is declared as
  # `mkOption { type = path; }`), so reading it on a host that never sets it
  # throws "accessed but has no value defined" rather than yielding null.
  # Hosts such as s-nodus declare their secrets with explicit per-secret
  # `sopsFile` and never set `defaultSopsFile`; they must not be forced here.
  #
  # `config.sops ? defaultSopsFile` is not enough: the attribute exists as soon
  # as the option is declared. Ask whether a *definition* exists instead, which
  # is what `options.sops.defaultSopsFile.isDefined` reports.
  defaultSopsFile =
    if options.sops.defaultSopsFile.isDefined then config.sops.defaultSopsFile else null;
  sopsFilePath =
    if cfg.sopsFile != null then
      cfg.sopsFile
    else
      defaultSopsFile;
  # `sopsFilePath` is a derivation input (usually a `relativeRepo.sourcePath`
  # fileset snapshot), not a path that can be read during evaluation under
  # pure eval. Read the key names through the real flake source path instead;
  # repository SOPS files are flat under `secrets/`.
  sopsFileRel =
    if sopsFilePath == null then
      null
    else
      "secrets/${builtins.baseNameOf (builtins.unsafeDiscardStringContext (toString sopsFilePath))}";
  sopsFileEvalPath =
    if sopsFileRel == null then null else relativeRepo.sourceModule sopsFileRel;
  sopsFileExists =
    sopsFileEvalPath != null && builtins.pathExists sopsFileEvalPath;
  # Human-readable form for assertion messages.
  sopsFileLabel =
    if sopsFileRel == null then
      "no SOPS file"
    else
      sopsFileRel;
  networkManagerEnabled = config.networking.networkmanager.enable;
  networkdEnabled = config.systemd.network.enable;

  keyFromLine =
    line:
    let
      match = builtins.match "^([A-Za-z0-9_-]+):.*$" line;
    in
    if match == null then null else builtins.elemAt match 0;

  sopsKeys =
    if sopsFileExists then
      lib.filter (key: key != null)
        (
          map keyFromLine (lib.splitString "\n" (builtins.readFile sopsFileEvalPath))
        )
    else
      [ ];

  wifiPrefixes =
    lib.filter (prefix: prefix != null) (
      map
        (
          key:
          let
            match = builtins.match "^(wifi-.*)-ssid$" key;
          in
          if match == null then null else builtins.elemAt match 0
        )
        sopsKeys
    );

  hasWifiProfiles = wifiPrefixes != [ ];
  hasWifiMacSecret = lib.elem "wifi-mac" sopsKeys;
  enableNetworkManagerProfiles = cfg.enable && hasWifiProfiles && networkManagerEnabled;

  hasSecret = name: lib.elem name sopsKeys;
  envName = name: lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name);
  envRef = name: "$" + envName name;
  placeholder = name: config.sops.placeholder.${name};

  wifiSecretNames =
    lib.unique (
      lib.flatten
        (
          map
            (
              prefix:
              [
                "${prefix}-ssid"
                "${prefix}-password"
              ]
              ++ lib.optional (hasSecret "${prefix}-key-mgmt") "${prefix}-key-mgmt"
            )
            wifiPrefixes
        )
      ++ lib.optional cfg.clonedMac.enable "wifi-mac"
    );

  envLines =
    lib.flatten
      (
        map
          (
            prefix:
            [
              "${envName "${prefix}-ssid"}=${placeholder "${prefix}-ssid"}"
              "${envName "${prefix}-password"}=${placeholder "${prefix}-password"}"
            ]
            ++ lib.optional (hasSecret "${prefix}-key-mgmt")
              "${envName "${prefix}-key-mgmt"}=${placeholder "${prefix}-key-mgmt"}"
          )
          wifiPrefixes
      )
    ++ lib.optional cfg.clonedMac.enable "${envName "wifi-mac"}=${placeholder "wifi-mac"}";

  mkProfile =
    prefix:
    let
      hasKeyMgmt = hasSecret "${prefix}-key-mgmt";
    in
    {
      name = prefix;
      value = {
        connection = {
          id = prefix;
          type = "wifi";
          autoconnect = true;
          autoconnect-priority = 100;
          permissions = "";
        };

        wifi = {
          mode = "infrastructure";
          ssid = envRef "${prefix}-ssid";
        } // lib.optionalAttrs cfg.clonedMac.enable {
          cloned-mac-address = envRef "wifi-mac";
        };

        wifi-security = {
          key-mgmt = if hasKeyMgmt then envRef "${prefix}-key-mgmt" else "sae";
          psk = envRef "${prefix}-password";
        };

        ipv4 = {
          method = "auto";
          may-fail = false;
        };

        ipv6 = {
          method = "auto";
          may-fail = true;
        };
      };
    };
in
{
  options.local.network.private = {
    enable = lib.mkEnableOption "private Wi-Fi profiles from SOPS secrets" // {
      default = true;
    };

    clonedMac.enable = lib.mkOption {
      type = lib.types.bool;
      default = hostName == "l-portal";
      description = "Apply the wifi-mac SOPS secret as NetworkManager's cloned Wi-Fi MAC address.";
    };

    sopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        SOPS file holding this host's private Wi-Fi secrets (the
        `wifi-<name>-ssid` / `-password` / `-key-mgmt` keys and `wifi-mac`).
        Defaults to `config.sops.defaultSopsFile`.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = !cfg.enable || !hasWifiProfiles || networkManagerEnabled || networkdEnabled;
          message = "Private Wi-Fi secrets exist in ${sopsFileRel}, but neither NetworkManager nor systemd-networkd is enabled.";
        }
        {
          assertion = !cfg.enable || !hasWifiProfiles || networkManagerEnabled;
          message = "Private Wi-Fi profile rendering currently supports NetworkManager. ${hostName} has Wi-Fi secrets but NetworkManager is disabled.";
        }
        {
          assertion = !cfg.enable || !hasWifiProfiles || !cfg.clonedMac.enable || hasWifiMacSecret;
          message = "Private Wi-Fi profile secrets in ${sopsFileLabel} require wifi-mac because local.network.private.clonedMac.enable is true.";
        }
        {
          assertion = !cfg.enable || !hasWifiMacSecret || cfg.clonedMac.enable;
          message = "wifi-mac exists in ${sopsFileLabel}, but local.network.private.clonedMac.enable is false. Refusing to clone Wi-Fi MAC on this host.";
        }
      ];
    }

    (lib.mkIf enableNetworkManagerProfiles {
      sops.secrets = lib.genAttrs wifiSecretNames (_: {
        sopsFile = sopsFilePath;
        owner = "root";
        group = "root";
        mode = "0400";
      });

      sops.templates."networkmanager-private.env" = {
        content = lib.concatStringsSep "\n" envLines + "\n";
        mode = "0400";
        restartUnits = [ "NetworkManager-ensure-profiles.service" ];
      };

      networking.networkmanager.ensureProfiles = {
        environmentFiles = [ config.sops.templates."networkmanager-private.env".path ];
        profiles = builtins.listToAttrs (map mkProfile wifiPrefixes);
      };

      system.activationScripts.removePersistentPrivateNetworkManagerProfiles = lib.stringAfter [ "etc" ] ''
        for profile in ${lib.escapeShellArgs wifiPrefixes}; do
          rm -f "/etc/NetworkManager/system-connections/$profile.nmconnection"
        done
      '';

      systemd.services.NetworkManager-ensure-profiles = {
        before = [ "NetworkManager-wait-online.service" ];
        wantedBy = [ "NetworkManager-wait-online.service" ];
        unitConfig.ConditionPathExists = config.sops.templates."networkmanager-private.env".path;
      };

      systemd.services.NetworkManager-wait-online.serviceConfig.ExecStart = lib.mkForce [
        ""
        "${pkgs.networkmanager}/bin/nm-online -q -t 120"
      ];
    })
  ];
}
