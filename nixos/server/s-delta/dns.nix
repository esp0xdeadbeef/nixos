{ config, lib, name, pkgs, relativeRepo, ... }:
let
  hostName = name;
  networkAddressesService = "${hostName}-network-addresses";
  networkAddressesUnit = "${networkAddressesService}.service";
  runtimeSopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";

  dnsKnotConfPath = config.sops.secrets."dns/knot_conf".path;
  dnsZonePath = config.sops.secrets."dns/zone_001".path;
  dnsZone2Path = config.sops.secrets."dns/zone_002".path;
  knotRuntimeZoneDir = "/run/knot/${hostName}-zones";

  waitForReadableFiles = label: paths: ''
    for path in ${lib.concatMapStringsSep " " lib.escapeShellArg paths}; do
      until [ -r "$path" ]; do
        echo "${label}: waiting for readable file: $path" >&2
        sleep 1
      done
    done
  '';

  prepareKnotRuntime = pkgs.writeShellApplication {
    name = "${hostName}-prepare-knot-runtime";
    runtimeInputs = [
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

      zone_dir=${lib.escapeShellArg knotRuntimeZoneDir}
      zone_001=${lib.escapeShellArg dnsZonePath}
      zone_002=${lib.escapeShellArg dnsZone2Path}

      install -d -m 0750 "$zone_dir"
      install -m 0640 "$zone_001" "$zone_dir/zone_001.db"
      install -m 0640 "$zone_002" "$zone_dir/zone_002.db"
    '';
  };
in
{
  sops.secrets = {
    "dns/knot_conf" = {
      sopsFile = runtimeSopsFile;
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    };

    "dns/zone_001" = {
      sopsFile = runtimeSopsFile;
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    };

    "dns_zones" = {
      sopsFile = runtimeSopsFile;
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    };

    "dns/zone_002" = {
      sopsFile = runtimeSopsFile;
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    };
  };

  # knot's listener config references addresses that this unit publishes; without
  # the ordering knot starts first and dies with a useless "Failed to start".
  systemd.services.${networkAddressesService}.before = [ "knot.service" ];

  # Let the module generate the config: hand-written knot YAML/conf was rejected
  # by the parser ("item 'zone' (invalid item)", "domain ... identifier not
  # supported"), and that schema is the module's job to know.
  # Nothing about the zones is written here: the list comes from SOPS and the
  # config is rendered at start, so adding a domain is a secret, not a code edit.
  services.knot = {
    enable = true;
    settingsFile = "/run/knot/knot.conf";
  };

  systemd.services.knot = {
    after = [ networkAddressesUnit ];
    requires = [ networkAddressesUnit ];
    preStart = lib.mkBefore ''
      ${waitForReadableFiles "knot" [
        dnsKnotConfPath
        dnsZonePath
        dnsZone2Path
      ]}
      ${lib.getExe prepareKnotRuntime}

      zone_list=$(tr -s ' \n' '\n' < ${config.sops.secrets.dns_zones.path})
      conf=/run/knot/knot.conf
      {
        echo "server:"
        echo "  listen: 0.0.0.0@53"
        echo "  listen: ::@53"
        echo "  rundir: /run/knot"
        echo "  user: knot"
        echo "keystore:"
        echo "  - id: default"
        echo "    backend: pem"
        echo "    config: /var/lib/knot/keys"
        echo "policy:"
        echo "  - id: default"
        echo "    keystore: default"
        echo "zone:"
        i=0
        for d in $zone_list; do
          i=$((i + 1))
          f=$(printf '%s/zone_%03d.db' ${lib.escapeShellArg knotRuntimeZoneDir} "$i")
          echo "  - domain: $d"
          echo "    file: $f"
          echo "    storage: /var/lib/knot"
          echo "    dnssec-policy: default"
          echo "    dnssec-signing: on"
        done
        echo "log:"
        echo "  - target: stderr"
        echo "    any: info"
      } > "$conf"
    '';
    serviceConfig.TimeoutStartSec = "5min";
  };

  networking.firewall.allowedTCPPorts = [ 53 ];
  networking.firewall.allowedUDPPorts = [ 53 ];
}
