{ config
, lib
, pkgs
, inputs
, relativeRepo
, ...
}:

let
  cfg = config.local.network.cobalt-wifi-client;

  ssidList = relativeRepo.sourcePath "profiles/nixos/network/ssids.txt";
  deriveSsid = pkgs.writeShellScript "derive-ssid" (
    builtins.readFile (relativeRepo.sourceModule "profiles/nixos/network/wifi-ssid-derive.sh")
  );

  envName = name: lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name);
  envVar = name: field: "${envName name}_${field}";
  shellVar = name: lib.replaceStrings [ "-" ] [ "_" ] name;
  yq = "${pkgs.yq-go}/bin/yq";

  # SSIDs are always derived at runtime from the generation seed; the cached
  # `ssid` field in the SOPS file exists only for `scripts/rekey wifi check`
  # and human inspection, never as an input here.
  mkCurrentLines = lib.concatMapStrings
    (net: ''
      ssid_${shellVar net.name}=$(${deriveSsid} "$seed" '${net.name}' ${ssidList} "$used")
      psk_${shellVar net.name}=$(${yq} -r '.generations.SEED["${net.name}"].psk' /run/secrets/cobalt-wifi)
      printf '%s=%s\n' '${envVar net.name "SSID"}' "$ssid_${shellVar net.name}" >> /run/cobalt-wifi.env
      printf '%s=%s\n' '${envVar net.name "PSK"}' "$psk_${shellVar net.name}" >> /run/cobalt-wifi.env
    '')
    cfg.networks;

  mkOldLines = lib.concatMapStrings
    (net: ''
      if [ -n "$old_seed" ] && [ "$old_seed" != "$seed" ]; then
        old_ssid_${shellVar net.name}=$(${deriveSsid} "$old_seed" '${net.name}' ${ssidList} "$old_used")
        old_psk_${shellVar net.name}=$(${yq} -r '.generations["OLD-SEED"]["${net.name}"].psk' /run/secrets/cobalt-wifi)
      else
        old_ssid_${shellVar net.name}=$ssid_${shellVar net.name}
        old_psk_${shellVar net.name}=$psk_${shellVar net.name}
      fi
      printf '%s=%s\n' '${envVar net.name "SSID_OLD"}' "$old_ssid_${shellVar net.name}" >> /run/cobalt-wifi.env
      printf '%s=%s\n' '${envVar net.name "PSK_OLD"}' "$old_psk_${shellVar net.name}" >> /run/cobalt-wifi.env
    '')
    cfg.networks;

  # NetworkManager has no per-profile "prefer this band" knob, so 5GHz
  # preference is expressed as profiles pinned to band "a" (5GHz) and "bg"
  # (2.4GHz). The SEED generation keeps higher priority; the OLD-SEED migration
  # generation is lower priority so the new SSID wins when both are in range,
  # while an un-updated AP (still advertising OLD-SEED) remains reachable.
  mkProfile =
    { generation, suffix, band, priority }:
    net:
    let
      idSuffix = lib.optionalString (generation == "old") "-rotation";
      id = net.name + idSuffix + suffix;
      ssidField = if generation == "old" then "SSID_OLD" else "SSID";
      pskField = if generation == "old" then "PSK_OLD" else "PSK";
    in
    {
      name = id;
      value = {
        connection = {
          inherit id;
          type = "wifi";
          autoconnect = true;
          autoconnect-priority = priority;
          permissions = "";
        };
        wifi = {
          mode = "infrastructure";
          ssid = "$" + envVar net.name ssidField;
          inherit band;
        };
        wifi-security = {
          key-mgmt = net.keyMgmt;
          psk = "$" + envVar net.name pskField;
        };
        ipv4.method = "auto";
        ipv6.method = "auto";
      };
    };

  mkProfiles =
    net: [
      (mkProfile { generation = "current"; suffix = ""; band = "a"; priority = net.priority; } net)
      (mkProfile { generation = "current"; suffix = "-2g4"; band = "bg"; priority = net.priority - 1; } net)
      (mkProfile { generation = "old"; suffix = ""; band = "a"; priority = net.priority - 2; } net)
      (mkProfile { generation = "old"; suffix = "-2g4"; band = "bg"; priority = net.priority - 3; } net)
    ];
in
{
  options.local.network.cobalt-wifi-client = {
    enable = lib.mkEnableOption "cobalt Wi-Fi client networks from the shared SOPS secret" // {
      default = true;
    };

    networks = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Network key in secrets/s-router-cobalt-wifi.yaml (unlock is intentionally excluded).";
          };
          keyMgmt = lib.mkOption {
            type = lib.types.str;
            description = "NetworkManager wifi-security.key-mgmt. The 5GHz Nighthawk radios are SAE (WPA3); the 2.4GHz ALFA is WPA2-PSK.";
          };
          priority = lib.mkOption {
            type = lib.types.int;
            default = -10;
            description = "NetworkManager autoconnect-priority. Higher wins; negative keeps manually-added (0) connections preferred.";
          };
        };
      });
      default = [
        { name = "cobalt-clients"; keyMgmt = "sae"; priority = -10; }
        { name = "cobalt-clients-vpn"; keyMgmt = "sae"; priority = -20; }
        { name = "cobalt-mgmt"; keyMgmt = "wpa-psk"; priority = -20; }
      ];
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets."cobalt-wifi" = {
      sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
      key = "";
      path = "/run/secrets/cobalt-wifi";
    };

    systemd.services.cobalt-wifi-env = {
      description = "Extract cobalt Wi-Fi credentials for NetworkManager";
      after = [ "sops-install-secrets.service" ];
      before = [ "NetworkManager-ensure-profiles.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
      ];
      serviceConfig.Type = "oneshot";
      script = ''
        umask 077
        seed=$(${yq} -r '.generations.SEED.seed' /run/secrets/cobalt-wifi)
        old_seed=$(${yq} -r '.generations["OLD-SEED"].seed // ""' /run/secrets/cobalt-wifi)
        used=/run/cobalt-wifi-used
        old_used=/run/cobalt-wifi-used-old
        rm -f "$used" "$old_used"
        : > /run/cobalt-wifi.env
        : > "$used"
        : > "$old_used"
        ${mkCurrentLines}
        ${mkOldLines}
      '';
    };

    networking.networkmanager.ensureProfiles = {
      environmentFiles = [ "/run/cobalt-wifi.env" ];
      profiles = builtins.listToAttrs (lib.concatMap mkProfiles cfg.networks);
    };
  };
}
