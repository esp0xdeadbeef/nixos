# Shared Wi-Fi AP builder for the cobalt nixos-shell AP VMs.
#
# One implementation of the hostapd plumbing (config generation, VAP creation,
# per-BSS systemd units, runtime SSID/PSK resolution) used by every AP radio,
# so a radio only declares its band settings and the plane set it carries. The
# plane set itself lives in ./wifi-ssids.nix.
#
# Each BSS runs its own hostapd process on its own VAP interface. This radio
# family cannot use a single hostapd with `bss=` sections: hostapd then derives
# the extra BSSIDs from the base MAC via bssid_mask, and the rt2800usb base
# (00:c0:ca:98:32:ff) is not aligned to the required mask, so hostapd refuses
# to start ("Start address must be the first address in the block"). Driving one
# process per VAP avoids BSSID derivation entirely.
#
# Usage:
#   (import ../wifi-ap.nix { inherit lib pkgs inputs relativeRepo; }) {
#     radio = { iface = "wlan0"; band = "2g"; channel = 11; country = "NL"; };
#     planes = spec.planes;       # from ../wifi-ssids.nix
#     deriveOrder = spec.deriveOrder;
#   }
#
# The builder returns a NixOS module fragment ({ systemd.services = ...; }).
{ lib
, pkgs
, inputs
, relativeRepo
}:
{
  # Radio / band description. The channel is a determined value, not scanned:
  #   "2g" -> hw_mode=g, 11n HT20 + short GI
  #   "5g" -> hw_mode=a, 11n + 11ac + 11ax, 80MHz
  radio
, # Planes to advertise on this radio (list from ./wifi-ssids.nix).
  planes
, # Deterministic SSID derivation order (from ./wifi-ssids.nix).
  deriveOrder
, # Also advertise OLD-SEED cobalt-clients on the 2.4GHz radio during migration.
  legacyClients ? false
,
}:
let
  ssidList = relativeRepo.sourcePath "profiles/nixos/network/ssids.txt";
  deriveSsid = pkgs.writeShellScript "derive-ssid" (
    builtins.readFile (relativeRepo.sourceModule "profiles/nixos/network/wifi-ssid-derive.sh")
  );

  ctrl = "/run/ap";

  legacyBasePlane = lib.findFirst (p: p.plane == "cobalt-clients") null planes;
  legacyEnabled = legacyClients && radio.band == "2g" && legacyBasePlane != null;
  legacyBase = if legacyEnabled then legacyBasePlane // { legacy = true; } else null;
  allPlanes = planes ++ lib.optional legacyEnabled legacyBase;

  # Give each plane a VAP interface. The first plane uses the radio's base
  # interface (the rt2800usb/mt7925u bring the base up as wlan0 reliably);
  # the rest are created as wlan0-1, wlan0-2, ...
  vaps = lib.imap0
    (i: p: p // { iface = if i == 0 then radio.iface else "${radio.iface}-${toString i}"; })
    allPlanes;

  varName = plane: lib.replaceStrings [ "-" ] [ "_" ] plane;
  planeId = v: if v.legacy or false then "${v.plane}-old" else v.plane;

  legacyVap = lib.findFirst (v: v.legacy or false) null vaps;
  clientsVap = lib.findFirst (v: v.plane == "cobalt-clients" && !(v.legacy or false)) null vaps;

  # "iface:planeId:bridge:keyMgmt" specs consumed by the conf loop.
  confSpecs = lib.concatMapStringsSep " " (v: "\"${v.iface}:${planeId v}:${v.bridge}:${v.keyMgmt}\"") vaps;

  # Shared 802.11 PHY settings (constant across the radio's BSSes). The channel
  # is a determined value; ap_isolate=1 keeps intra-BSS frames going through the
  # policy point instead of being bridged client-to-client at L2.
  #
  # noscan=1 on the 5GHz/80MHz radio: each plane runs its own hostapd process on
  # its own VAP on the same single-radio phy, and the pre-start HT scan picks a
  # primary channel per process. In an 80MHz block that choice is not unique
  # (36/40/44/48), so the first VAP can latch onto one primary (e.g. 40) while a
  # later one keeps the configured one (36). The two then disagree on the same
  # wiphy and the stray VAP silently stops beaconing its SSID. Skipping the scan
  # pins every VAP to radio.channel so they agree. The 2.4GHz single-channel case
  # has no such ambiguity and keeps the scan.
  phyLines =
    if radio.band == "2g" then
      ''
        hw_mode=g
        channel=${toString radio.channel}
        wmm_enabled=1
        country_code=${radio.country}
        ieee80211n=1
        ht_capab=[SHORT-GI-20]
        ap_isolate=1
      ''
    else if radio.band == "6g" then
    # 6 GHz: no legacy 11b/g; HE mandatory, 80 MHz. The primary channel must
    # be a 6 GHz PSC channel (e.g. 37) and op_class selects the 6 GHz band.
      ''
        hw_mode=a
        op_class=131
        channel=${toString radio.channel}
        noscan=1
        wmm_enabled=1
        country_code=${radio.country}
        ieee80211n=1
        ht_capab=[SHORT-GI-20][SHORT-GI-40]
        ieee80211ac=1
        vht_oper_chwidth=1
        vht_oper_centr_freq_seg0_idx=${toString radio.vhtCenterIdx}
        vht_capab=[SHORT-GI-80][SHORT-GI-160][MAX-MPDU-11454]
        ieee80211ax=1
        he_oper_chwidth=1
        he_oper_centr_freq_seg0_idx=${toString radio.vhtCenterIdx}
        ap_isolate=1
      ''
    else
      ''
        hw_mode=a
        channel=${toString radio.channel}
        noscan=1
        wmm_enabled=1
        country_code=${radio.country}
        ieee80211n=1
        ht_capab=[HT40+][SHORT-GI-20][SHORT-GI-40]
        ieee80211ac=1
        vht_oper_chwidth=1
        vht_oper_centr_freq_seg0_idx=${toString radio.vhtCenterIdx}
        vht_capab=[SHORT-GI-80][SHORT-GI-160][MAX-MPDU-11454]
        ieee80211ax=1
        he_oper_chwidth=1
        he_oper_centr_freq_seg0_idx=${toString radio.vhtCenterIdx}
        ap_isolate=1
      '';

  servedPlanes = map (p: p.plane) planes;

  # Every served plane whose SSID is derived must have a declared derivation
  # order, otherwise the radio would guess an SSID. Fail closed instead.
  missingDerive = lib.filter (p: lib.hasPrefix "derive:" p.ssid && !(lib.elem p.plane deriveOrder)) planes;

  # Derive each served plane's SSID purely from seed:plane: the derivation is a
  # pure function of seed:plane, so every band computes the same SSID for a
  # plane and no shared runtime state is needed.
  deriveLinesPure = lib.concatMapStrings
    (plane: ''
      ssid_${varName plane}=$(${deriveSsid} "$seed" ${plane} ${ssidList} /dev/null)
    '')
    (lib.filter (p: lib.elem p servedPlanes) deriveOrder);

  secretSsidLines = lib.concatMapStrings
    (p:
      lib.optionalString (lib.hasPrefix "secret:" p.ssid) ''
        ssid_${varName p.plane}=$("$YQ" -r '.${lib.removePrefix "secret:" p.ssid}.ssid' "$SEC")
      '')
    planes;

  pskLines = lib.concatMapStrings
    (p: ''
      pass_${varName p.plane}=$("$YQ" -r '.generations.SEED["${p.pskKey}"].psk' "$SEC")
    '')
    planes;

  caseArms = lib.concatMapStringsSep "\n"
    (v: ''
      ${planeId v}) ssid="$ssid_${varName v.plane}${lib.optionalString (v.legacy or false) "_old"}"; pass="$pass_${varName v.plane}${lib.optionalString (v.legacy or false) "_old"}"; ready=${if v.legacy or false then "$legacy_ready" else "1"} ;;
    '')
    vaps;

  legacyDeriveLines = lib.optionalString legacyEnabled ''
    ssid_${varName "cobalt-clients"}_old=""
    pass_${varName "cobalt-clients"}_old=""
    seed_old=$("$YQ" -r '.generations["OLD-SEED"].seed // ""' "$SEC")
    legacy_ready=0
    if [ -n "$seed_old" ] && [ "$seed_old" != "$seed" ]; then
      ssid_${varName "cobalt-clients"}_old=$(${deriveSsid} "$seed_old" cobalt-clients ${ssidList} /dev/null)
      pass_${varName "cobalt-clients"}_old=$("$YQ" -r '.generations["OLD-SEED"]["cobalt-clients"].psk // ""' "$SEC")
      if [ -n "$pass_${varName "cobalt-clients"}_old" ]; then legacy_ready=1; fi
    fi
  '';

  hostapdConf = pkgs.writeShellScript "make-ap-hostapd-conf" ''
    set -euo pipefail
    mkdir -p /run/ap
    YQ=${pkgs.yq-go}/bin/yq
    SEC=/run/secrets/cobalt-wifi
    seed=$("$YQ" -r '.generations.SEED.seed' "$SEC")

    # SSIDs are a pure function of seed:plane, so every radio derives the same
    # SSID for a given plane without sharing any runtime state.  (The derivation
    # is collision-free for the cobalt plane set; passing /dev/null as the
    # used-list disables the cross-plane probing that would otherwise make the
    # result depend on evaluation order and diverge between bands.)
    ${deriveLinesPure}
    # Fixed (non-derived) SSIDs.
    ${secretSsidLines}

    # Passphrases.
    ${pskLines}

    # Migration BSS: OLD-SEED cobalt-clients on 2.4GHz, only when the old
    # generation exists and differs from the current seed.
    ${legacyDeriveLines}

    # One config per VAP, one hostapd process per config.
    for spec in ${confSpecs}; do
      iface="''${spec%%:*}"
      rest="''${spec#*:}"
      plane="''${rest%%:*}"
      rest="''${rest#*:}"
      bridge="''${rest%%:*}"
      keyMgmt="''${rest#*:}"
      ready=1
      case "$plane" in
        ${caseArms}
      esac
      if [ "$ready" != 1 ]; then
        rm -f "/run/ap/$iface.conf"
        continue
      fi
      # disable_pmksa_caching: a stale AP-side PMKSA for a client's (often
      # randomised) MAC makes hostapd offer a cached PMKID that the client can
      # no longer use; the association then succeeds but the key handshake
      # never completes, which Android reports as "authorization problems".
      # Forcing a full SAE/4-way every time removes that failure mode.
      cat > /run/ap/$iface.conf <<EOF
    ctrl_interface=${ctrl}
    logger_stdout_level=0
    logger_syslog_level=0
    interface=$iface
    driver=nl80211
    ssid=$ssid
    ${phyLines}
    wpa=2
    wpa_key_mgmt=$keyMgmt
    wpa_pairwise=CCMP
    wpa_passphrase=$pass
    bridge=$bridge
    disable_pmksa_caching=1
    EOF
      # WPA3/SAE requires protected management frames.
      if [ "$keyMgmt" = "SAE" ]; then
        echo "ieee80211w=2" >> /run/ap/$iface.conf
      fi
    done
  '';

  # Create every VAP that is not the radio's base interface.
  vapCreateIndexes = lib.range 1 (lib.length vaps - 1);
  ifaceOf = i: (lib.elemAt vaps i).iface;
  # Give every VAP a deterministic, locally-administered MAC derived from the
  # radio base MAC at runtime.  All VAPs on an mt7996 phy otherwise share the
  # base MAC and the kernel refuses to bring more than one up ("Name not unique
  # on network"), so hostapd can only start the first BSS.  Offset the last
  # octet by the VAP index and set the local bit (0x02) of the first octet.
  vapCreate = lib.concatMapStrings
    (i: ''
      for _ in $(seq 1 30); do
        if [ -d /sys/class/net/${ifaceOf i} ]; then break; fi
        ${pkgs.iw}/bin/iw phy "$phy" interface add ${ifaceOf i} type __ap 2>/dev/null || true
        sleep 1
      done
      ${pkgs.iproute2}/bin/ip link set ${ifaceOf i} down 2>/dev/null || true
      ${pkgs.iproute2}/bin/ip link set ${ifaceOf i} address $(macAddr ${ifaceOf i}) 2>/dev/null || true
    '')
    vapCreateIndexes;

  mkApUnit =
    v: {
      name = "ap-${v.iface}";
      value = {
        description = "WiFi AP ${v.iface} (${v.plane}) on bridge ${v.bridge}";
        wantedBy = [ "multi-user.target" ];
        after = [ "ap-conf-${radio.iface}.service" "ap-vap-${radio.iface}.service" ];
        requires = [ "ap-conf-${radio.iface}.service" "ap-vap-${radio.iface}.service" ];
        path = [
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.iproute2
        ];
        unitConfig = lib.optionalAttrs (v.legacy or false) {
          ConditionPathExists = "/run/ap/${v.iface}.conf";
        };
        serviceConfig = {
          ExecStart = "${pkgs.hostapd}/bin/hostapd /run/ap/${v.iface}.conf";
          Restart = "always";
          RestartSec = 3;
        };
        # Start hostapd when the BRIDGE DEVICE EXISTS, not when it is `state UP`.
        #
        # An AP bridge's carrier comes from the VAP that hostapd itself brings
        # up: before hostapd runs the BSS has no carrier, so the bridge is
        # NO-CARRIER and `ip link` prints `state DOWN`/`state LOWERLAYERDOWN`.
        # Requiring `state UP` here is circular -- it waits 30s for a condition
        # only this unit can create, then `exit 1`, and the BSS never comes up.
        # That made every AP plane depend on some OTHER, physical member giving
        # the bridge carrier: with no cable in the trunk the whole clients SSID
        # was dead even though the radio, the SSID and the plane were all fine
        # (measured on s-nodus: wlan30 members cobalt-lan.30/mxl_lan3 both
        # carrier 0, every ap-wlp1s-* unit looping in auto-restart, VAPs
        # `state DOWN`, while the very same SSID on a wired-fed plane worked).
        #
        # Wifi must not depend on a physical adapter, so the guard is now only
        # "the bridge this BSS is bridged onto exists".  hostapd then enslaves
        # the VAP, the VAP supplies carrier, and the bridge comes up -- the
        # correct direction of causality.
        preStart = ''
          for _ in $(seq 1 30); do
            ${pkgs.iproute2}/bin/ip link show ${v.bridge} >/dev/null 2>&1 && exit 0
            sleep 1
          done
          echo "ap-${v.iface}: bridge ${v.bridge} never appeared" >&2
          exit 1
        '';
      };
    };
  legacyGuardUnit = "cobalt-wifi-legacy-guard-${radio.iface}";
  legacyGuardServices = lib.optionalAttrs legacyEnabled {
    ${legacyGuardUnit} = {
      description = "Retire the OLD-SEED cobalt-clients BSS after the idle grace window";
      after = [ "ap-conf-${radio.iface}.service" ];
      path = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.iw
        pkgs.systemd
      ];
      serviceConfig.Type = "oneshot";
      script = ''
        set -euo pipefail
        new_iface=${clientsVap.iface}
        old_iface=${legacyVap.iface}
        old_unit=ap-${legacyVap.iface}.service
        state=/run/cobalt-wifi-legacy-guard.state
        grace=86400
        now=$(date +%s)
        count_authorized() {
          local iface="$1" out
          out=$(${pkgs.iw}/bin/iw dev "$iface" station dump 2>/dev/null || true)
          if printf '%s\n' "$out" | grep -q 'authorized:'; then
            printf '%s\n' "$out" | awk '/^Station /{if (a) c++; a=0; next} /authorized: yes/{a=1} END{if (a) c++; print c+0}'
          else
            printf '%s\n' "$out" | grep -c '^Station ' || true
          fi
        }
        new_count=$(count_authorized "$new_iface")
        old_count=$(count_authorized "$old_iface")
        if ! systemctl is-active --quiet "$old_unit"; then
          if [ "$new_count" -eq 0 ]; then
            systemctl start "$old_unit" || true
          fi
          rm -f "$state"
          exit 0
        fi
        if [ "$new_count" -gt 0 ] && [ "$old_count" -eq 0 ]; then
          since=$(cat "$state" 2>/dev/null || true)
          if ! [[ "$since" =~ ^[0-9]+$ ]]; then
            since=$now
            printf '%s\n' "$since" > "$state"
          fi
          if [ $((now - since)) -ge "$grace" ]; then
            systemctl stop "$old_unit" || true
            rm -f "$state"
          fi
        else
          rm -f "$state"
        fi
      '';
    };
  };
  legacyGuardTimers = lib.optionalAttrs legacyEnabled {
    ${legacyGuardUnit} = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "1min";
        Unit = "${legacyGuardUnit}.service";
      };
    };
  };
in
assert lib.assertMsg (missingDerive == [ ])
  "wifi-ap: planes missing from deriveOrder: ${toString (map (p: p.plane) missingDerive)}";
{
  systemd.services = {
    "ap-conf-${radio.iface}" = {
      description = "Generate hostapd AP configs for ${radio.iface}";
      wantedBy = [ "multi-user.target" ];
      after = [ "ap-vap-${radio.iface}.service" "sops-install-secrets.service" ];
      requires = [ "ap-vap-${radio.iface}.service" ];
      path = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnugrep
        pkgs.iproute2
        pkgs.iw
        pkgs.yq-go
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = hostapdConf;
      };
    };

    "ap-vap-${radio.iface}" = {
      description = "Create the AP VAPs for ${radio.iface}";
      wantedBy = [ "multi-user.target" ];
      path = [
        pkgs.coreutils
        pkgs.gawk
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        phy=$(cat /sys/class/net/${radio.iface}/phy80211/name 2>/dev/null || echo phy0)
        base=$(cat /sys/class/net/${radio.iface}/address 2>/dev/null)
        # macAddr NAME: base MAC with the first octet's local bit set and the
        # last two octets replaced by a hash of the interface name, so every BSS
        # on the phy has a distinct, stable address regardless of band.
        macAddr() {
          local h=$(printf '%s' "$1" | cksum | ${pkgs.gawk}/bin/awk '{print $1}')
          ${pkgs.gawk}/bin/awk -v h="$h" -F: '{
            printf "%02x:%s:%s:%s:%02x:%02x\n", (strtonum("0x" $1) + 2), $2, $3, $4, (h % 256), (int(h / 256) % 256)
          }' <<< "$base"
        }
        ${vapCreate}
      '';
    };
  } // lib.listToAttrs (map mkApUnit vaps) // legacyGuardServices;
  systemd.timers = legacyGuardTimers;
}
