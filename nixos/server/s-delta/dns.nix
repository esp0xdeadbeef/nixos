{ config, lib, name, pkgs, relativeRepo, ... }:
let
  hostName = name;
  networkAddressesService = "${hostName}-network-addresses";
  networkAddressesUnit = "${networkAddressesService}.service";
  runtimeSopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";

  # The zones are DATA, not code: `dns_inventory` (encrypted) is the record set
  # of every zone this host serves, and the zone files are rendered from it at
  # start by render_zone.py. No domain is written in this file, and the zone
  # list is the inventory's own set of keys, so adding a zone is one `sops set`.
  #
  # This is R4.3 of docs/dns-requirements.md: our DNS has to be able to produce
  # its zones without asking the provider. Before this, the zone files were
  # blobs rendered by the web repository's mirror out of the provider's answers,
  # which made a provider change silently become our zone -- the mirror could
  # only ever confirm that the copy equalled the thing it was copied from.
  #
  # The inventory is the source; `scripts/check-dns-inventory.sh` checks it
  # without a network and the web repository's mirror compares it against what
  # the provider actually answers (R5), until the delegation reaches us (R3).
  inventory = config.sops.secrets.dns_inventory.path;
  zoneListFile = "${knotRuntimeZoneDir}/zones.txt";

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

  # Render every zone the inventory holds into the directory the config expects,
  # in one deterministic order that the zone list next to it records. The
  # renderer rejects DNSSEC material, owners outside the zone and a second
  # record at a CNAME owner, so a broken inventory fails the start instead of
  # loading a half-correct zone.
  prepareInventory = pkgs.writeShellApplication {
    name = "${hostName}-render-dns-inventory";
    runtimeInputs = [ pkgs.python3 pkgs.coreutils ];
    text = ''
      inventory=${lib.escapeShellArg inventory}
      zones_dir=${lib.escapeShellArg knotRuntimeZoneDir}
      list=${lib.escapeShellArg zoneListFile}
      renderer=${lib.escapeShellArg "${./render_zone.py}"}

      install -d -m 0755 "$zones_dir"
      python3 "$renderer" --inventory "$inventory" --list > "$list"

      i=0
      while read -r zone; do
        [ -n "$zone" ] || continue
        i=$((i + 1))
        file=$(printf '%s/zone_%03d.db' "$zones_dir" "$i")
        python3 "$renderer" --inventory "$inventory" --zone "$zone" --out "$file"
        chmod 0644 "$file"
      done < "$list"
      # knot reads the staged files read-only and the directory is not
      # secret (the inventory is); this host runs in an id-mapped container
      # where `chown` to another uid returns EPERM, so the files are staged
      # world-readable instead of group-owned by `knot`.
      chmod 0644 "$list"
      chmod 0755 "$zones_dir"
    '';
  };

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
        # ACME DNS-01 tokens are written by the admin-app pods over the
        # cluster/Nebula network; localhost is used by operator checks.  Only
        # cluster-internal sources may send dynamic updates.
        echo "  - id: local-update"
        echo "    address: [ 127.0.0.1, ::1, 10.42.0.0/16, 100.64.0.0/16, 100.66.0.0/16 ]"
        echo "    action: update"
        echo "zone:"
        i=0
        for d in $(tr -s ' ' '\n' < "$zone_list" | grep -v '^$'); do
          i=$((i + 1))
          f=$(printf '%s/zone_%03d.db' "$zones_dir" "$i")
          if [ ! -r "$f" ]; then
            echo "knot: the inventory names '$d' but $f was not rendered" >&2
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
          echo "    acl: [ transfer-peers, local-update ]"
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
      [ -n "$zone_list" ] || { echo "--zone-list is required" >&2; exit 2; }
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

    # The record set of every served zone, as JSON. `key` makes sops-nix write
    # only this value, so the renderer reads a JSON document and never has to
    # parse the surrounding YAML.
    dns_inventory = {
      sopsFile = runtimeSopsFile;
      key = "dns_inventory";
      owner = "knot";
      group = "knot";
      mode = "0440";
      restartUnits = [ "knot.service" ];
    };
  };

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
      # Unconditional, not "only when missing": the archive is the source of
      # truth for the signing identity, and this host already carried an LMDB
      # from an earlier keystore that knot cannot load. Restoring only when the
      # database is absent would leave exactly that unusable state in place and
      # look like a signing bug. Any key added with keymgr must be re-archived,
      # or the next start drops it -- which is the discipline dns-dnssec.md asks
      # for, because an unarchived key is a key the DS cannot describe.
      ${pkgs.gnutar}/bin/tar xzf ${config.sops.secrets."dns-keystore".path} -C "$dir"
      ${pkgs.coreutils}/bin/chown -R knot:knot "$dir"
      # knot's own layout: the LMDB at the root of the KASP directory, the PEM
      # files under its `keys` subdirectory.
      ${pkgs.coreutils}/bin/chmod 0600 "$dir"/*.mdb "$dir"/keys/*.pem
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
    "d /run/knot 0777 root root -"
  ];

  services.knot = {
    enable = true;
    settingsFile = knotConfigFile;
  };

  systemd.services.knot = {
    after = [ networkAddressesUnit "knot-keystore.service" ];
    requires = [ networkAddressesUnit "knot-keystore.service" ];
    preStart = lib.mkBefore ''
      ${waitForReadableFiles "knot" [ inventory config.sops.secrets.dns_transfer_peers.path ]}
      # Bind only the public addresses. A wildcard bind captures
      # 127.0.0.53 as well and prevents systemd-resolved from starting its
      # local stub, which breaks libc/Postfix resolution on this host.
      v4_line=$(${pkgs.iproute2}/bin/ip -4 -o addr show dev enp1s0 scope global | ${pkgs.coreutils}/bin/head -n1)
      set -- $v4_line
      v4_addr="''${4%%/*}"
      if [ -z "$v4_addr" ]; then
        echo "knot: no public IPv4 address on enp1s0" >&2
        exit 1
      fi
      v6_line=$(${pkgs.iproute2}/bin/ip -6 -o addr show dev enp1s0 scope global | ${pkgs.coreutils}/bin/head -n1)
      set -- $v6_line
      v6_addr="''${4%%/*}"
      # Public :53 remains Knot's authoritative/DNSSEC/AXFR listener; the
      # preprod overlay :53 belongs to the dedicated edge Unbound instance, so
      # Knot's overlay-bound update listener uses a separate non-53 port.
      listen_args="--listen $v4_addr@53 --listen ${config.local.etcd.preprod.ip}@5354"
      if [ -n "$v6_addr" ]; then
        listen_args="$listen_args --listen $v6_addr@53"
      fi
      ${lib.getExe prepareKnotRuntime}
      ${lib.getExe prepareInventory}
      ${lib.getExe renderKnotConfig} \
        --conf ${knotConfigFile} \
        --zone-list ${zoneListFile} \
        --zones-dir ${knotRuntimeZoneDir} \
        --peers ${config.sops.secrets.dns_transfer_peers.path} \
        --db-dir ${knotDatabaseDir} \
        --rundir /run/knot \
        --user knot \
        $listen_args
    '';
    serviceConfig.TimeoutStartSec = "5min";
    # The preStart helper queries interface addresses via netlink before knotd
    # starts; the default sandbox only permits INET/INET6/UNIX.
    serviceConfig.RestrictAddressFamilies = lib.mkForce [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
      "AF_NETLINK"
    ];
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
    };
    script = ''
      set -euo pipefail
      out=/run/knot/ds.txt
      tmp=$(mktemp "$out.XXXXXX")
      ${lib.getExe knotDs} --conf ${knotConfigFile} --zone-list ${zoneListFile} > "$tmp"
      chmod 0644 "$tmp"
      mv "$tmp" "$out"
    '';
  };

  environment.systemPackages = [ knotDs ];

  networking.firewall.allowedTCPPorts = [ 53 5354 ];
  networking.firewall.allowedUDPPorts = [ 53 5354 ];
}
