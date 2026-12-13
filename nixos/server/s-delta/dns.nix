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
  # Persistent database directory (impermanence keeps /var/lib/knot): the KASP
  # database, the timers and the journal live here, the keystore in its `keys`
  # subdirectory -- which is exactly the layout of the archive in SOPS.
  knotDatabaseDir = "/var/lib/knot";
  # knot keeps the KASP database, the timers and the PEM files of its default
  # keystore inside the database directory: `<db>/keys` and `<db>/keys/keys`.
  knotKeystoreDir = "${knotDatabaseDir}/keys";
  knotConfigFile = "/run/knot/knot.conf";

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
  # Zone data is staged *unsigned*. knot is the signer here: if a zone file
  # already carries RRSIG/DNSKEY/NSEC records, knot serves those instead of
  # signing with the keys in its keystore, and the DS published for the keystore
  # key then matches nothing the zone actually serves. Strip any DNSSEC material
  # so the served chain always corresponds to `keymgr ... ds`.
  stageZoneFiles = lib.concatMapStrings
    (zoneSecret: ''
      ${pkgs.gawk}/bin/awk '!/[[:space:]](RRSIG|DNSKEY|NSEC3PARAM|NSEC3|NSEC)[[:space:]]/' \
        ${lib.escapeShellArg config.sops.secrets.${zoneSecret}.path} \
        > ${lib.escapeShellArg "${knotRuntimeZoneDir}/${baseNameOf zoneSecret}.db"}
      chmod 0640 ${lib.escapeShellArg "${knotRuntimeZoneDir}/${baseNameOf zoneSecret}.db"}
    '')
    dnsZoneNames;

  # The config is rendered by a checked-in script instead of an inline heredoc:
  # it is the one piece that decides whether the server signs, which keystore it
  # signs from and which peers may transfer, so it has to be runnable outside
  # the host (see docs/dns-requirements.md R4) and not only during a boot.
  renderKnotConfig = pkgs.writeShellApplication {
    name = "${hostName}-render-knot-config";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused ];
    text = ''
      conf=""; zone_list=""; zones_dir=""; peers_file=""
      db_dir=""; rundir="/run/knot"; user="knot"
      listen=()

      while [ $# -gt 0 ]; do
        case "$1" in
          --conf) conf=$2; shift 2 ;;
          --zone-list) zone_list=$2; shift 2 ;;
          --zones-dir) zones_dir=$2; shift 2 ;;
          --peers) peers_file=$2; shift 2 ;;
          --db-dir) db_dir=$2; shift 2 ;;
          --rundir) rundir=$2; shift 2 ;;
          --user) user=$2; shift 2 ;;
          --listen) listen+=("$2"); shift 2 ;;
          *) echo "unknown option: $1" >&2; exit 2 ;;
        esac
      done

      for required in conf zone_list zones_dir peers_file db_dir; do
        [ -n "''${!required}" ] || { echo "missing --''${required//_/-}" >&2; exit 2; }
      done
      [ ''${#listen[@]} -gt 0 ] || { echo "missing --listen" >&2; exit 2; }

      # One ACL rule carrying every peer address (the `address` item is a list),
      # referenced from each zone as `acl: [ transfer-peers ]`. These are the
      # provider's nameservers: they are the only party that has to pull a zone
      # from us (R4.2), so they are the only party allowed to.
      peers=$(tr -s ' ' '\n' < "$peers_file" | grep -v '^$' | tr '\n' ',' | sed 's/,$//')

      {
        echo "server:"
        for addr in "''${listen[@]}"; do echo "  listen: $addr"; done
        echo "  rundir: $rundir"
        echo "  user: $user"
        # Where the KASP database, the timers and the journal live. Without this
        # knot looks for them under `$localstatedir/lib/knot/keys`, does not find
        # the database restored from SOPS, and every zone fails to load with
        # "failed to initialize signing context (not exists)" -- which is what a
        # signed zone looks like when its key database is unreadable.
        echo "database:"
        echo "  storage: $db_dir"
        # One explicit keystore. No `config`: the PEM directory then stays
        # knot's own default, `<kasp-db>/keys`, which is the layout keymgr
        # writes and the layout the SOPS archive must therefore have. Pointing
        # it elsewhere is silently ignored by keymgr, and the mismatch shows up
        # later as "failed to load private key" with no hint about the path.
        echo "keystore:"
        echo "  - id: default"
        echo "    backend: pem"
        echo "policy:"
        echo "  - id: default"
        echo "    keystore: default"
        echo "    single-type-signing: on"
        # Keys are ours and only ours: `manual: on` forbids knot from generating
        # or rolling a key on its own. Automatic management is what produced a
        # KSK the zone never published while a second key did the signing, and a
        # DS derived from that state cannot be right. A new key is added by
        # keymgr into the archived keystore, never at boot.
        echo "    manual: on"
        echo "acl:"
        echo "  - id: transfer-peers"
        echo "    address: [ $peers ]"
        echo "    action: transfer"
        echo "zone:"
        i=0
        for d in $(tr -s ' ' '\n' < "$zone_list" | grep -v '^$'); do
          i=$((i + 1))
          f=$(printf '%s/zone_%03d.db' "$zones_dir" "$i")
          if [ ! -r "$f" ]; then
            echo "knot: dns_zones names '$d' but $f was not staged -- align dns_zones with dns/zone_NNN in secrets/s-delta.yaml" >&2
            exit 1
          fi
          echo "  - domain: $d"
          echo "    file: $f"
          # We are the signer. R4 in docs/dns-requirements.md: the zones must be
          # served signed from our own keystore at all times, because the only
          # window in which the delegation can be moved to us (the provider's
          # joined zone) has no second chance to prepare the signing identity.
          # A single CSK is published and used, so `keymgr ... ds` always
          # describes what the server actually returns.
          echo "    dnssec-signing: on"
          # Assign the policy explicitly. Without this knot falls back to its
          # built-in default policy, which manages keys *automatically*: it
          # generated a KSK/ZSK pair next to our CSK and signed with both, so
          # the DNSKEY set contained keys we never archived and `keymgr ds`
          # described only one of them.
          echo "    dnssec-policy: default"
          # The staged file is unsigned master data that is replaced whenever the
          # provider's copy changes. `difference-no-serial` merges it into the
          # journal without trusting the file's SOA serial, so our own serial
          # keeps moving up instead of jumping around with the provider's.
          echo "    zonefile-load: difference-no-serial"
          echo "    journal-content: all"
          # Explicit transfer permission for the provider's nameservers, so a
          # joined (secondary) zone can be created in the panel without waiting
          # for another deployment.
          echo "    acl: [ transfer-peers ]"
          # Never write the signed zone back to the staged file: it would be
          # re-loaded as DNSSEC material that may not match the keystore the DS
          # is derived from.
          echo "    zonefile-sync: -1"
        done
        echo "log:"
        echo "  - target: stderr"
        echo "    any: info"
      } > "$conf"
    '';
  };

  # R4.4: the DS we would submit at the registrar comes out of our own KASP
  # database, not out of a copy of somebody else's digest. It reads the same
  # config knot runs with, so the DS always describes the key that is signing.
  knotDs = pkgs.writeShellApplication {
    name = "${hostName}-dns-ds";
    runtimeInputs = [ pkgs.knot-dns pkgs.coreutils ];
    text = ''
      conf=${lib.escapeShellArg knotConfigFile}
      zone_list=""
      while [ $# -gt 0 ]; do
        case "$1" in
          --conf) conf=$2; shift 2 ;;
          --zone-list) zone_list=$2; shift 2 ;;
          *) echo "unknown option: $1" >&2; exit 2 ;;
        esac
      done
      if [ -z "$zone_list" ]; then
        zone_list=${config.sops.secrets.dns_zones.path}
      fi

      [ -r "$conf" ] || { echo "no knot config at $conf (is knot running?)" >&2; exit 1; }

      fail=0
      for zone in $(tr -s ' ' '\n' < "$zone_list" | grep -v '^$'); do
        echo ";; $zone"
        # Digest 2 (SHA-256) only: every .nl registrar we use accepts it and
        # publishing SHA-1 alongside it adds nothing.
        if ! keymgr -c "$conf" "$zone" ds digest=2; then
          echo "  no DS available for $zone -- is the zone signed by the keystore?" >&2
          fail=1
        fi
      done
      exit "$fail"
    '';
  };

  prepareKnotRuntime = pkgs.writeShellApplication {
    name = "${hostName}-prepare-knot-runtime";
    runtimeInputs = [
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

      install -d -m 0750 ${lib.escapeShellArg knotRuntimeZoneDir}
      ${stageZoneFiles}

      # The zone data is re-rendered on every start, so any journal left from a
      # previous generation is stale and takes precedence over the file: knot
      # replayed it and kept answering with the old record set (no apex AAAA, no
      # CAA) even though the staged zone had them. The keystore is the only
      # thing that has to survive a restart, and it lives under /persist.
      rm -f /var/lib/knot/journal/* /persist/var/lib/knot/journal/* 2>/dev/null || true
    '';
  };
in
{
  sops.secrets = {
    # The signing identity lives in SOPS, not only on this box: the box is meant
    # to be disposable, and a regenerated keystore would silently publish a new
    # DS. The archive holds the private keys *and* the LMDB that indexes them --
    # restoring only the .pem files made knot generate fresh keys with different
    # tags, which is the same as losing the identity.
    "dns-keystore" = {
      sopsFile = relativeRepo.sourcePath "secrets/dns-keystore.tar.gz";
      format = "binary";
      mode = "0400";
      restartUnits = [ "knot-keystore.service" "knot.service" ];
    };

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

  # Restore the keystore before knot starts: knot signs every zone from it, so a
  # missing keystore is not a degraded mode, it is no DNSSEC at all.
  systemd.services.knot-keystore = {
    description = "Restore the DNSSEC keystore from SOPS";
    wantedBy = [ "knot.service" ];
    before = [ "knot.service" ];
    # Secrets on this host are installed during activation, not by a
    # sops-install-secrets unit (that unit does not exist here), so ordering
    # against it would make this service unstartable.
    # tar shells out to gzip; a unit without a PATH cannot find it.
    path = with pkgs; [ coreutils gnutar gzip ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      set -euo pipefail
      dir=${lib.escapeShellArg knotKeystoreDir}
      ${pkgs.coreutils}/bin/install -d -m 0770 -o knot -g knot "$dir"
      if [ ! -s "$dir/data.mdb" ]; then
        ${pkgs.gnutar}/bin/tar xzf ${config.sops.secrets."dns-keystore".path} -C "$dir"
        ${pkgs.coreutils}/bin/chown -R knot:knot "$dir"
        # knot's own layout: the LMDB at the root of the KASP directory, the PEM
        # files under its `keys` subdirectory.
        ${pkgs.coreutils}/bin/chmod 0600 "$dir"/*.mdb "$dir"/keys/*.pem
      fi
    '';
  };

  # knot's runtime state directories must be writable by the knot user; created
  # by hand as root they made the zone load fail with "operation not permitted".
  systemd.tmpfiles.rules = [
    "d /persist/var/lib/knot 0770 knot knot -"
    "d /persist/var/lib/knot/keys 0770 knot knot -"
    "d /persist/var/lib/knot/timers 0770 knot knot -"
    "d /persist/var/lib/knot/journal 0770 knot knot -"
    "d /var/lib/knot 0770 knot knot -"
    "d /run/knot 0775 root knot -"
  ];

  services.knot = {
    enable = true;
    settingsFile = knotConfigFile;
  };

  systemd.services.knot = {
    after = [ networkAddressesUnit "knot-keystore.service" ];
    requires = [ networkAddressesUnit "knot-keystore.service" ];
    preStart = lib.mkBefore ''
      ${waitForReadableFiles "knot" ([ config.sops.secrets.dns_zones.path config.sops.secrets.dns_transfer_peers.path ] ++ map (n: config.sops.secrets.${n}.path) dnsZoneNames)}
      ${lib.getExe prepareKnotRuntime}
      ${lib.getExe renderKnotConfig} \
        --conf ${knotConfigFile} \
        --zone-list ${config.sops.secrets.dns_zones.path} \
        --zones-dir ${knotRuntimeZoneDir} \
        --peers ${config.sops.secrets.dns_transfer_peers.path} \
        --db-dir ${knotDatabaseDir} \
        --rundir /run/knot \
        --user knot \
        --listen 0.0.0.0@53 \
        --listen ::@53
    '';
    serviceConfig.TimeoutStartSec = "5min";
  };

  # The DS for the migration window, kept where an operator can read it without
  # remembering the keymgr invocation: the registrar has no API for it and the
  # value is hand-copied once.
  systemd.services.knot-ds = {
    description = "Record the DS of the signing key for each served zone";
    wantedBy = [ "multi-user.target" ];
    after = [ "knot.service" ];
    wants = [ "knot.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "knot";
      Group = "knot";
    };
    script = ''
      set -euo pipefail
      out=/run/knot/ds.txt
      tmp=$(mktemp "$out.XXXXXX")
      ${lib.getExe knotDs} --conf ${knotConfigFile} --zone-list ${config.sops.secrets.dns_zones.path} > "$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" "$out"
    '';
  };

  environment.systemPackages = [ knotDs ];

  networking.firewall.allowedTCPPorts = [ 53 ];
  networking.firewall.allowedUDPPorts = [ 53 ];
}
