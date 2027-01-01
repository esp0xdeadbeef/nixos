{ config, lib, pkgs, inputs, relativeRepo, ... }:

# Host-level Wi-Fi AP for s-nodus using the on-board MediaTek MT7996
# (Wi-Fi 7, tri-band). Reuses the shared hostapd builder
# (../wifi-ap.nix, ../wifi-ssids.nix) and binds every BSS directly onto the
# renderer-owned tenant bridges:
#
#   cobalt-clients      -> vlan30       (VLAN 30, clients)
#   cobalt-clients-vpn  -> clients-vpn  (VLAN 31)
#   cobalt-mgmt         -> mgmt         (VLAN 10)
#   cobalt-unlock       -> unlock       (VLAN 90)
#
# The renderer creates those bridges/VLAN children and gives each a unique
# always-up dummy member (FS-992), so the AP planes need no host-created
# bridges, VLAN children, veth links or carrier workaround. Naming the bridge
# is platform binding only; network meaning remains in the canonical model.
let
  spec = import ../../virtual-machine/nixos-shell-vm/wifi-ssids.nix;
  cfg = config.local.sNodusWifi;

  apModule = import ../../virtual-machine/nixos-shell-vm/wifi-ap.nix {
    inherit lib pkgs inputs relativeRepo;
  };

  mkRadio =
    { band, iface, channel, vhtCenterIdx ? null, planes }:
    apModule {
      radio = { inherit band iface channel country; } // lib.optionalAttrs (vhtCenterIdx != null) { inherit vhtCenterIdx; };
      inherit planes;
      inherit (spec) deriveOrder;
      legacyClients = true;
    };

  country = "NL";

  bridgeFor = plane:
    if builtins.hasAttr plane cfg.planeBridges then
      cfg.planeBridges.${plane}
    else
      throw "s-nodus wifi-ap: no rendered bridge binding for Wi-Fi plane '${plane}'";

  planes = map (p: p // { bridge = bridgeFor p.plane; }) spec.planes;

  # 6 GHz forbids pre-RSNA security methods, so only the SAE (WPA3) planes may
  # be advertised there; the WPA-PSK planes (mgmt, unlock) are 2.4/5 GHz only.
  saePlanes = builtins.filter (p: p.plane == "cobalt-clients" || p.plane == "cobalt-clients-vpn") planes;
in
{
  options.local.sNodusWifi = {
    planeBridges = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        cobalt-clients = "vlan30";
        cobalt-clients-vpn = "clients-vpn";
        cobalt-mgmt = "mgmt";
        cobalt-unlock = "unlock";
      };
      description = ''
        Map of intent Wi-Fi plane -> renderer-owned host bridge. These are the
        cobalt site's realized transit bridges; the renderer owns their netdevs,
        VLAN children, addresses and always-up dummy carrier members.
      '';
    };
  };

  imports = [
    (mkRadio { band = "2g"; iface = "wlp1s0"; channel = 6; planes = planes; })
    (mkRadio { band = "5g"; iface = "wlp1s-5"; channel = 36; vhtCenterIdx = 42; planes = planes; })
    (mkRadio { band = "6g"; iface = "wlp1s-6"; channel = 37; vhtCenterIdx = 47; planes = saePlanes; })
  ];

  config = {
    hardware.enableRedistributableFirmware = true;
    environment.systemPackages = with pkgs; [ iw ];

    sops.secrets."cobalt-wifi" = {
      sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
      key = "";
      path = "/run/secrets/cobalt-wifi";
    };

    # MT7996 exposes a single netdev (wlp1s0); the builder manages VAPs on the
    # radio's base interface. For 5/6 GHz the base interfaces (wlp1s-5/wlp1s-6)
    # are created on phy0 here first.
    systemd.services.ap-vap-extra = {
      description = "Create the MT7996 per-band AP base interfaces";
      wantedBy = [ "multi-user.target" ];
      before = [ "ap-vap-wlp1s0.service" "ap-vap-wlp1s-5.service" "ap-vap-wlp1s-6.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 10;
      };
      script = ''
        set -euo pipefail
        base=$(cat /sys/class/net/wlp1s0/address 2>/dev/null || echo 00:00:00:00:00:00)
        macAddr() {
          local h=$(printf '%s' "$1" | cksum | ${pkgs.gawk}/bin/awk '{print $1}')
          ${pkgs.gawk}/bin/awk -v h="$h" -F: '{printf "%02x:%s:%s:%s:%02x:%02x\n", (strtonum("0x" $1)+2), $2,$3,$4, (h%256), (int(h/256)%256)}' <<< "$base"
        }
        for iface in wlp1s-5 wlp1s-6; do
          for _ in $(seq 1 30); do
            [ -d /sys/class/net/$iface ] && break
            ${pkgs.iw}/bin/iw phy phy0 interface add $iface type __ap 2>/dev/null || true
            sleep 1
          done
          ${pkgs.iproute2}/bin/ip link set $iface down 2>/dev/null || true
          ${pkgs.iproute2}/bin/ip link set $iface address $(macAddr $iface) 2>/dev/null || true
        done

        # Fail loudly if the phy was not ready; Restart retries.
        missing=""
        for iface in wlp1s-5 wlp1s-6; do
          [ -d /sys/class/net/$iface ] || missing="$missing $iface"
        done
        if [ -n "$missing" ]; then
          echo "ap-vap-extra: could not create:$missing (phy0 not ready?)" >&2
          exit 1
        fi
      '';
    };
  };
}
