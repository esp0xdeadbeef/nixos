{ config, lib, name, pkgs, relativeRepo, ... }:
let
  hostName = name;
  networkAddressesService = "${hostName}-network-addresses";
  networkAddressesUnit = "${networkAddressesService}.service";
  runtimeSopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";

  # The zones are DATA, not code: `dns_zones` names them and each zone has its
  # own zone-file secret. No domain is written anywhere in this file, and the
  # count is derived from the attrset below rather than spelled out, so adding a
  # zone is two `sops set` calls (the name in dns_zones, the file in
  # dns/zone_NNN) plus one line in the attrset below.
  #
  # This used to be a `dns/knot_conf` blob: a whole hand-written knot config
  # inside SOPS, with the domains and the zone-file paths hardcoded in it. It was
  # encrypted, so it never leaked, but it was still the wrong shape -- adding a
  # domain meant editing YAML that only exists in a secret, and the file it
  # described drifted from the secrets that actually held the zones (it named
  # zone_001/zone_002 by hand while the zone list came from elsewhere).
  # These files are generated, not written by hand: the www repository's
  # mirror script renders them from the provider's authoritative answers and
  # its documentation describes the `sops set` install step. The provider is
  # the authority; knot serves a copy, and each zone file names its generator.
  dnsZoneSecrets = {
    "dns/zone_001" = { };
    "dns/zone_002" = { };
    "dns/zone_003" = { };
  };
  dnsZoneNames = builtins.attrNames dnsZoneSecrets;

  knotRuntimeZoneDir = "/run/knot/${hostName}-zones";

  waitForReadableFiles = label: paths: ''
    for path in ${lib.concatMapStringsSep " " lib.escapeShellArg paths}; do
      until [ -r "$path" ]; do
        echo "${label}: waiting for readable file: $path" >&2
        sleep 1
      done
    done
  '';

  # Stage every declared zone under the name the rendered config expects:
  # dns/zone_001 -> zone_001.db, ... in the same order `dns_zones` lists them.
  # Zone data is staged *unsigned* and served unsigned: the provider signs these
  # zones, so any DNSSEC material a copied file carried would be a second
  # identity that no published DS matches. Strip it unconditionally.
  stageZoneFiles = lib.concatMapStrings
    (zoneSecret: ''
      ${pkgs.gawk}/bin/awk '!/[[:space:]](RRSIG|DNSKEY|NSEC3PARAM|NSEC3|NSEC)[[:space:]]/' \
        ${lib.escapeShellArg config.sops.secrets.${zoneSecret}.path} \
        > ${lib.escapeShellArg "${knotRuntimeZoneDir}/${baseNameOf zoneSecret}.db"}
      chmod 0640 ${lib.escapeShellArg "${knotRuntimeZoneDir}/${baseNameOf zoneSecret}.db"}
    '')
    dnsZoneNames;

  prepareKnotRuntime = pkgs.writeShellApplication {
    name = "${hostName}-prepare-knot-runtime";
    runtimeInputs = [
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

      install -d -m 0750 ${lib.escapeShellArg knotRuntimeZoneDir}
      install -d -m 0770 -o knot -g knot /run/knot/storage
      ${stageZoneFiles}

      # The zone data is re-rendered on every start, so any journal left from a
      # previous generation is stale and takes precedence over the file: knot
      # replayed it and kept answering with the old record set (no apex AAAA, no
      # CAA) even though the staged zone had them.
      rm -f /var/lib/knot/journal/* /persist/var/lib/knot/journal/* 2>/dev/null || true
    '';
  };
in
{
  sops.secrets = {
    "dns_transfer_peers" = {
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
  } // lib.mapAttrs
    (_: _: {
      sopsFile = runtimeSopsFile;
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    })
    dnsZoneSecrets;

  # knot's listener config references addresses that this unit publishes; without
  # the ordering knot starts first and dies with a useless "Failed to start".
  systemd.services.${networkAddressesService}.before = [ "knot.service" ];

  # Let the module generate the config: hand-written knot YAML/conf was rejected
  # by the parser ("item 'zone' (invalid item)", "domain ... identifier not
  # supported"), and that schema is the module's job to know. Nothing about the
  # zones is written here: the list comes from SOPS and the config is rendered at
  # start, so adding a domain is a secret, not a code edit.
  # No signing identity is loaded here: the zones are mirrors of what the
  # registrar/provider serves and signs, and knot serves them with
  # `dnssec-signing: off`. A keystore that nothing signs with is dead weight --
  # and worse, it was the thing that made a stale `NS` RRset look harmless while
  # it kept the registry from publishing the provider's DS. The archive is still
  # in `secrets/` for a zone we might sign ourselves one day; it is not wired
  # into any unit.

  # knot's runtime state directories must be writable by the knot user; created
  # by hand as root they made the zone load fail with "operation not permitted".
  systemd.tmpfiles.rules = [
    "d /persist/var/lib/knot 0770 knot knot -"
    "d /persist/var/lib/knot/journal 0770 knot knot -"
  ];

  services.knot = {
    enable = true;
    settingsFile = "/run/knot/knot.conf";
  };

  systemd.services.knot = {
    after = [ networkAddressesUnit ];
    requires = [ networkAddressesUnit ];
    preStart = lib.mkBefore ''
      ${waitForReadableFiles "knot" ([ config.sops.secrets.dns_zones.path ] ++ map (n: config.sops.secrets.${n}.path) dnsZoneNames)}
      ${lib.getExe prepareKnotRuntime}

      zone_list=$(tr -s ' \n' '\n' < ${config.sops.secrets.dns_zones.path})
      conf=/run/knot/knot.conf
      {
        echo "server:"
        echo "  listen: 0.0.0.0@53"
        echo "  listen: ::@53"
        echo "  rundir: /run/knot"
        echo "  user: knot"
        # One ACL rule carrying every peer address (the `address` item is a
        # list), referenced from each zone as `acl: [ transfer-peers ]`.
        peers=$(tr -s ' \n' ',' < ${config.sops.secrets.dns_transfer_peers.path} | sed 's/,$//')
        echo "acl:"
        echo "  - id: transfer-peers"
        echo "    address: [ $peers ]"
        echo "    action: transfer"
        echo "zone:"
        i=0
        for d in $zone_list; do
          i=$((i + 1))
          f=$(printf '%s/zone_%03d.db' ${lib.escapeShellArg knotRuntimeZoneDir} "$i")
          if [ ! -r "$f" ]; then
            echo "knot: dns_zones names '$d' but $f was not staged -- align dns_zones with dns/zone_NNN in secrets/s-delta.yaml" >&2
            exit 1
          fi
          echo "  - domain: $d"
          echo "    file: $f"
          # Runtime state (journal, timers). It must never outlive a start: the
          # journal takes precedence over the rendered zone file, and a stale one
          # kept answering with an old record set (no AAAA/CAA).
          echo "    storage: /run/knot/storage"
          # The mirrored zones are signed by the provider, whose DS the
          # registry publishes. Signing them here as well would create a second
          # identity that no DS matches; it is exactly the state that left one
          # domain with a registry DS the TLD zone refused to publish. knot
          # serves the copied RRsets unsigned and only ever answers on the
          # inside of the mesh.
          echo "    dnssec-signing: off"
          # Explicit transfer permission, kept for an external secondary that
          # might pull our copy; the current model has the provider serve the
          # zone itself, so nothing exercises this today.
          echo "    acl: [ transfer-peers ]"
          # Never write anything back to the staged file: the staged copy is
          # regenerated from the provider, and a rewritten file would drift.
          echo "    zonefile-sync: -1"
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
