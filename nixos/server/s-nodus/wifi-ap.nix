{ config, lib, pkgs, inputs, relativeRepo, ... }:

# Host-level Wi-Fi AP for s-nodus using the on-board MediaTek MT7996
# (Wi-Fi 7, tri-band).  This reuses the SAME implementation the cobalt AP VMs
# (s-ap-nighthawk / s-ap-alfa) run: ../wifi-ap.nix (the shared hostapd builder,
# SSID derivation, VAP creation, runtime PSK from /run/secrets/cobalt-wifi) and
# ../wifi-ssids.nix (the plane set), but hosted on the s-nodus host rather than
# in a VM.  The MT7996 has full mainline AP support (driver mt7996e: 3 radios,
# 19 interfaces/band), so no kernel patches are required (unlike the USB mt7925
# in the Nighthawk VM).
#
# Topology: the AP bridges its BSSes onto the cobalt tenant planes, which are
# VLANs on the cobalt LAN trunk, exactly as the AP VMs do:
#   cobalt-clients      VLAN 30 -> clients bridge (vlan30)
#   cobalt-clients-vpn  VLAN 31 -> bridge ap-clients-vpn
#   cobalt-mgmt         VLAN 10 -> bridge ap-mgmt
#   cobalt-unlock       VLAN 90 -> bridge ap-unlock
# so Wi-Fi is just another access medium onto the same tenants as the wired
# ports.  The host already terminates VLAN 30 as `vlan30`; the AP therefore
# reuses `vlan30` as its clients bridge (a port cannot belong to two bridges,
# and sharing the L2 is exactly the intent) and creates the other three.
#
# WHICH trunk those VLANs come off is realization data, not a constant: prod
# terminates the access VLANs off `br-cobalt-lan` (fed by the router VM's vhost
# tap), while the container shapes (cobalt-router-new) hand the physical trunk
# jack `mxl_lan0` to `br-lan-trunk` instead (prod-network inventory
# `uplinks.trunk.bridge`) and leave `br-cobalt-lan` with no member at all.
# Building the AP VLAN children on `br-cobalt-lan` there yields NO-CARRIER
# bridges, and every AP's preStart then loops forever waiting for `state UP`.
# `trunkBridge` therefore defaults to the prod value so this module's prod
# output is unchanged, and a container-shaped host overrides it.
#
# All interface names are <= IFNAMSIZ (15): plane bridges <= 14, VAPs are
# <base>-N, VLAN children cobalt-lan.NN are 13.
let
  spec = import ../../virtual-machine/nixos-shell-vm/wifi-ssids.nix;
  cfg = config.local.sNodusWifi;

  apModule = import ../../virtual-machine/nixos-shell-vm/wifi-ap.nix {
    inherit lib pkgs inputs relativeRepo;
  };

  # Interface name budget (IFNAMSIZ): <base>-N VAPs, plane bridges <= 14.
  mkRadio =
    { band, iface, channel, vhtCenterIdx ? null, planes }:
    apModule {
      radio = { inherit band iface channel country; } // lib.optionalAttrs (vhtCenterIdx != null) { inherit vhtCenterIdx; };
      inherit planes;
      inherit (spec) deriveOrder;
      # On 2.4GHz only, keep the OLD-SEED cobalt-clients BSS during seed
      # migration; the builder enables it when the radio band is 2g.
      legacyClients = true;
    };

  country = "NL";

  # The builder bridges each BSS onto the bridge named in wifi-ssids.nix.  On
  # the host the clients plane (VLAN 30) is already terminated as the `vlan30`
  # bridge by cobalt-bridges.nix, and a port cannot be in two bridges, so point
  # the clients plane at that bridge; the other planes get their own bridges.
  bridgeFor = plane:
    if plane == "cobalt-clients" then cfg.clientsBridge else "ap-${lib.removePrefix "cobalt-" plane}";

  # Rewrite the plane set so each plane bridges onto the host's actual bridge.
  planes = map (p: p // { bridge = bridgeFor p.plane; }) spec.planes;

  # 6 GHz forbids pre-RSNA security methods, so only the SAE (WPA3) planes may be
  # advertised there; the WPA-PSK planes (mgmt, unlock) are 2.4/5 GHz only.
  saePlanes = builtins.filter (p: p.plane == "cobalt-clients" || p.plane == "cobalt-clients-vpn") planes;

  # Containers this module may anchor, kept only if the configuration being
  # built actually defines them. A specialisation is `base // delta`, so this
  # host module is evaluated for BOTH the prod boot and the router trial; the
  # `access-*` containers exist only in the latter. Gating on their presence is
  # what stops the test path leaking an anchor unit (and the containers it
  # names) into prod. See the `ap-plane-anchors` definition for the failure this
  # caused: a prod boot that started and failed router containers.
  anchorContainers = map (v: lib.head (lib.splitString ":" v)) (lib.attrValues cfg.planeAnchors);
  # Enable the anchor/container-shaped mode only when EVERY plane anchor's
  # access container exists.  Checking only "some exists" could turn a host
  # with one unrelated fixture container named access-clients into the
  # container-shaped mode (and skip the host VLAN children) while the other
  # plane gateways are absent.
  anchoredContainers =
    if builtins.all (name: config.containers ? ${name}) anchorContainers
    then anchorContainers
    else [ ];
in
{
  options.local.sNodusWifi = {
    trunkBridge = lib.mkOption {
      type = lib.types.str;
      default = "br-cobalt-lan";
      description = ''
        Bridge the access VLANs are terminated on, i.e. the bridge that carries
        the cobalt LAN trunk into the router.

        This is realization data from the deployment inventory
        (prod-network/*/inventory-cobalt.nix `uplinks.trunk.bridge`), not a
        constant: prod terminates the access VLANs off `br-cobalt-lan` (kept
        alive by the router VM's vhost tap), while the container shapes give
        the physical trunk port `mxl_lan0` to `br-lan-trunk` and leave
        `br-cobalt-lan` memberless.

        The default preserves the production wiring, so a host that does not
        override this emits exactly the units it always did.
      '';
    };

    clientsBridge = lib.mkOption {
      type = lib.types.str;
      default = "vlan30";
      description = ''
        Bridge the `cobalt-clients` BSSes are enslaved to. The host already
        terminates clients VLAN 30 as this bridge, and a port cannot belong to
        two bridges, so the AP shares it rather than creating its own.

        This bridge must be self-sufficient: its only guaranteed members are
        AP VAPs (which supply carrier once hostapd starts) plus whatever the
        renderer attaches. It must NOT be assumed that a physical port keeps
        it populated -- that assumption held until boot
        26.05.20261113.f1e5c35, when both of its members (`mxl_lan3`,
        `cobalt-lan.30`) had no carrier and the whole clients plane was down
        while the radio was fine. See
        network-site-esp/GAMP/FS/README.md

        Carrier is necessary but not sufficient: a carrier-UP bridge with no
        gateway still breaks Wi-Fi. See `planeAnchors`, which supplies the
        tenant veth that gives this plane a router.
      '';
    };

    planeAnchors = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      # The four client-facing planes, and the tenant whose container serves
      # each.  ap-unlock must be anchored by access-unlock too: the Tang
      # container on that bridge is a workload, not the gateway, so relying on
      # its veth left the unlock SSID with no DHCP/router path.
      #
      # `cobalt-clients` uses clientsBridge rather than a literal, so a host
      # that renames the clients plane keeps a working anchor.
      default = {
        ${cfg.clientsBridge} = "access-clients:${cfg.clientsBridge}";
        ap-clients-vpn = "access-clients-vpn:clients-vpn";
        ap-mgmt = "access-mgmt:mgmt";
        # The unlock plane is anchored by the access-unlock tenant veth, the
        # same way the other access planes are.  The Tang container also sits
        # on ap-unlock, but it is a service inside the tenant, not the tenant
        # gateway: without access-unlock's veth on the AP bridge a Wi-Fi client
        # on cobalt-unlock associates and has no DHCP/default route, and the
        # wired unlock bridge is left without its gateway.
        ap-unlock = "access-unlock:unlock";
      };
      example = { ap-mgmt = "access-mgmt:mgmt"; };
      description = ''
        Map of AP plane bridge -> `container:tenantBridge`.

        An AP bridge is only an access medium: the plane's gateway lives in an
        `access-<tenant>` container, whose veth (`accc-cli-50f`, `accm-mgm-194`,
        ...) is created by `nixos-containers` and enslaved by the renderer to
        the *tenant* bridge (`clients`, `clients-vpn`, `mgmt`) -- NOT to the AP
        bridge. A BSS bridged to an AP plane therefore reaches association and
        completes the WPA handshake, then has nowhere to get an address: the
        client waits, gives up, and deauthenticates itself with reason 3
        (DEAUTH_LEAVING). hostapd looks healthy throughout, which is why this
        reads as "the radio is fine but clients cannot join".

        Measured on s-nodus, boot 26.05.20261113.f1e5c35: `vlan30` had three
        AP VAPs forwarding yet `fdb_n_learned 0` and `ra=0`; a station joined
        at 15:33:22 ("pairwise key handshake completed") and was gone by
        15:33:40. Enslaving the `access-clients` veth into `vlan30` produced an
        RA router on the plane immediately and the same station then held for
        60s+ at -69 dBm.

        The veth name is not derivable in Nix (it is `acc` + a container prefix
        + a hash), so it is *discovered* at runtime: every interface inside the
        named container is resolved to its host peer, and the one already on
        `tenantBridge` is the anchor. `tenantBridge` is therefore required
        input, not a guess -- `access-clients` serves `clients`, which is not
        named after the container.

        Every client-facing AP plane needs its access container's tenant veth
        here; a service container on the same bridge (Tang) does not supply the
        tenant gateway.
      '';
    };
  };

  imports = [
    # 2.4 GHz and 5 GHz carry the full intent SSID set.
    (mkRadio { band = "2g"; iface = "wlp1s0"; channel = 6; planes = planes; })
    (mkRadio { band = "5g"; iface = "wlp1s-5"; channel = 36; vhtCenterIdx = 42; planes = planes; })
    # 6 GHz carries only the SAE planes (see saePlanes).
    (mkRadio { band = "6g"; iface = "wlp1s-6"; channel = 37; vhtCenterIdx = 47; planes = saePlanes; })
  ];

  config = {

    # Wi-Fi firmware (MT7996 blobs).
    hardware.enableRedistributableFirmware = true;

    # `iw` on the host, not just inside a container.
    #
    # Debugging this AP kept needing the radio's own view -- which stations are
    # associated, on which VAP, with what signal -- and `iw` was only reachable
    # under /nix/store/*/bin/iw by guessing a hash path. `ip link` shows the
    # bridge side and hostapd's journal shows the handshake, but neither shows
    # "is anyone actually associated", which is the question that separates a
    # radio fault from a plane fault.
    environment.systemPackages = with pkgs; [ iw ];

    # The cobalt Wi-Fi secret (same file/fields the AP VMs read).
    sops.secrets."cobalt-wifi" = {
      sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
      key = "";
      path = "/run/secrets/cobalt-wifi";
    };

    # MT7996 exposes a single netdev (wlp1s0); the builder manages VAPs on the
    # radio's base interface but assumes that base already exists (it reads the
    # phy from /sys/class/net/<base>/phy80211).  For 5/6 GHz the base interfaces
    # (wlp1s-5 / wlp1s-6) must be created on phy0 first.  ap-vap-extra runs before
    # ap-vap and the per-BSS hostapd units.
    #
    # It `wants` but does NOT `require` ap-planes.  This unit only creates
    # interfaces on phy0 and touches no bridge, so the plane bridges are
    # irrelevant to it -- and a hard `requires` here was the cascade that took
    # 5 GHz and 6 GHz down together: every BSS `requires` ap-vap-<radio>,
    # which `requires` ap-vap-extra, which `requires` ap-planes.  When
    # ap-planes failed at boot, that failure propagated all the way up and
    # wlp1s-5/wlp1s-6 were never created (measured on s-nodus: only wlp1s0
    # existed, and all 5/6 GHz units were dead).  `wants` still pulls ap-planes
    # in and keeps the ordering, but a bridge failure can no longer kill the
    # per-band interfaces.
    #
    # Restart=on-failure: a oneshot that fails once (radio not yet probed, phy
    # busy) now retries by itself instead of needing `systemctl start` by hand.
    # Each pass recreates whatever is missing and leaves existing interfaces
    # alone, so retrying is idempotent.
    systemd.services.ap-vap-extra = {
      description = "Create the MT7996 per-band AP base interfaces";
      wantedBy = [ "multi-user.target" ];
      after = [ "ap-planes.service" ];
      wants = [ "ap-planes.service" ];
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
          # Distinct locally-administered MAC; the phy otherwise shares the base
          # MAC and the kernel refuses to bring more than one interface up.
          ${pkgs.iproute2}/bin/ip link set $iface down 2>/dev/null || true
          ${pkgs.iproute2}/bin/ip link set $iface address $(macAddr $iface) 2>/dev/null || true
        done

        # Hard post-condition.  Without it this unit "succeeds" after silently
        # failing to create the interface (the `|| true` in the loop swallows
        # the error), and the first visible symptom is 5/6 GHz simply missing,
        # with no failed unit to point at.  Failing here makes the cause
        # explicit and lets Restart=on-failure retry once the phy is ready.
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

    # Host-side trunk VLAN children + plane bridges the AP bridges into.
    #
    # These are created by a systemd oneshot running `ip`, NOT by
    # systemd-networkd netdevs: networkd does not reliably create a bridge plus
    # the VLAN children enslaved to it in a single pass, so on some boots
    # cobalt-lan.{10,31,90} and the ap-* bridges never come up -- the bridges then
    # stay NO-CARRIER and every BSS whose preStart waits for `bridge state UP`
    # fails to start (the whole 2.4/5 GHz AP silently disappears).  Creating them
    # explicitly is deterministic and orderable.
    #
    # VLAN 30 already exists as the clients bridge (cobalt-bridges.nix), so the
    # clients plane reuses it; only the other three planes are built here. The
    # trunk these VLAN children are created on follows `local.sNodusWifi.trunkBridge`
    # so a container-shaped host (trial) builds them on the bridge that actually
    # carries the physical trunk instead of the memberless `br-cobalt-lan`.
    #
    # The trunk is waited for INSIDE the script, not by a unit dependency.
    # A `requires`/`after` on `sys-subsystem-net-devices-<trunk>.device` looks
    # correct but is not: the bridge is a virtual netdev created by
    # systemd-networkd at runtime, so its udev device unit does not exist yet
    # when systemd builds the boot transaction.  systemd then records a
    # not-found dependency and fails this job at transaction time -- even
    # though the device unit goes `active (plugged)` 78s earlier on this host
    # (boot 47f2b654: br-cobalt-lan plugged 06:05:07, "Dependency failed for
    # ap-planes.service" 06:06:25).  The job never retries, so ap-mgmt /
    # ap-clients-vpn / ap-unlock were never created, every BSS bridged onto
    # them looped forever in start-pre waiting for `state UP`, and ap-vap-extra
    # (requires=ap-planes) also failed -- taking 5/6 GHz down with it because
    # wlp1s-5/wlp1s-6 were never made.  Polling the link is what ap-vap-extra
    # already does for the base interfaces: deterministic and recoverable.
    systemd.services.ap-planes = {
      description = "Create the cobalt AP VLAN children and plane bridges";
      wantedBy = [ "multi-user.target" ];
      before = [ "ap-vap-extra.service" ];
      # Order against the device unit when it exists, but do NOT require it: a
      # missing-at-transaction-time device unit must not fail the job.
      after = [ "sys-subsystem-net-devices-${cfg.trunkBridge}.device" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Self-heal if the trunk bridge appears late (networkd slow, or the
        # board boots before the cobalt VM taps br-cobalt-lan): retry instead of
        # leaving the plane bridges missing until someone notices.
        Restart = "on-failure";
        RestartSec = 10;
      };
      path = [ pkgs.iproute2 pkgs.gnugrep pkgs.coreutils pkgs.gawk ];
      script = ''
        set -euo pipefail
        trunk=${cfg.trunkBridge}
        renderer_owned_bridges=${if anchoredContainers != [ ] then "1" else "0"}

        # Bounded wait for the trunk bridge networkd creates.  ~60s is well
        # inside the boot budget and far longer than networkd needs to create
        # a bridge from its .netdev; failing loudly beats silently starting the
        # VLAN children on a link that does not exist (ip link add would then
        # create link-less VLANs that never carry a frame).
        for _ in $(seq 1 60); do
          ip link show "$trunk" >/dev/null 2>&1 && break
          sleep 1
        done
        if ! ip link show "$trunk" >/dev/null 2>&1; then
          echo "ap-planes: trunk bridge $trunk never appeared" >&2
          exit 1
        fi

        if [ "$renderer_owned_bridges" = 1 ]; then
          # Container-shaped router specialization: the renderer already owns
          # the tenant bridges and their trunk VLAN children.  Creating a
          # second VLAN child on the trunk would put the same VLAN on two
          # bridges; ap-plane-anchors then connects those bridges into one L2,
          # which would form a physical loop through the trunk.  Create only
          # the AP access-medium bridges here; ap-plane-anchors joins them to
          # the renderer's tenant bridges.
          for br in ap-mgmt ap-clients-vpn ap-unlock; do
            ip link show "$br" >/dev/null 2>&1 || ip link add name "$br" type bridge
            ip link set "$br" up
          done
        else
        # (vlan child, vlan id, plane bridge) triples, matching the plane set
        # in wifi-ssids.nix.  The clients plane is NOT here: it bridges onto
        # the host's own vlan30 (see clientsBridge).
        # The VLAN ID may already be allocated on this parent under ANOTHER
        # name: networkd creates its own trunk children (br-lan-trunk.31,
        # br-lan-trunk.90, ...) from the `20-cobalt-lan.NN` netdevs.  `ip link
        # show cobalt-lan.31` then correctly reports "does not exist" while
        # `ip link add ... type vlan id 31` fails with "VLAN device already
        # exists" -- the ID, not the name, is the collision.  With `set -e`
        # that aborted the loop at VLAN 31, so ap-unlock was never created and
        # every container behind it died with "Failed to add interface vb-tang
        # to bridge ap-unlock: No such device".  Reuse the existing child when
        # the ID is taken instead of failing.
        existing_vlan_if() {
          local tag="$1" parent
          parent=$(basename "$(readlink -f "/sys/class/net/$trunk")")
          while IFS='|' read -r name vid pdev; do
            name=$(echo "$name" | tr -d ' ')
            vid=$(echo "$vid" | tr -d ' ')
            pdev=$(echo "$pdev" | tr -d ' ')
            [ "$vid" = "$tag" ] && [ "$pdev" = "$parent" ] && { echo "$name"; return 0; }
          done < /proc/net/vlan/config
          return 1
        }

        for spec in \
          "cobalt-lan.10 10 ap-mgmt" \
          "cobalt-lan.31 31 ap-clients-vpn" \
          "cobalt-lan.90 90 ap-unlock"; do
          set -- $spec
          vlan_if=$1; vlan_id=$2; br=$3
          ip link show "$br" >/dev/null 2>&1 || ip link add name "$br" type bridge
          ip link set "$br" up
          if ! ip link show "$vlan_if" >/dev/null 2>&1; then
            if other=$(existing_vlan_if "$vlan_id"); then
              echo "ap-planes: VLAN $vlan_id on $trunk is $other, using it for $vlan_if" >&2
              vlan_if=$other
            else
              ip link add link "$trunk" name "$vlan_if" type vlan id "$vlan_id"
            fi
          fi
          ip link set "$vlan_if" up
          ip link set "$vlan_if" master "$br"
        done
        for br in ap-mgmt ap-clients-vpn ap-unlock; do
          ip link set "$br" up
        done
        fi
      '';
    };

    # Give each AP plane the tenant veth that serves it, so the plane has a
    # ROUTER and not merely carrier.
    #
    # Creating the bridges (ap-planes) and supplying a gateway are two
    # different questions and only the first was ever answered. A wireless
    # client on a bridge whose only members are AP VAPs associates fine -- the
    # VAP supplies carrier -- completes the WPA handshake, then has nowhere to
    # get an address, so it deauthenticates itself (reason 3, DEAUTH_LEAVING)
    # and hostapd reports nothing wrong. On boot 26.05.20261113.f1e5c35 that is
    # exactly what `vlan30` did: 3 VAPs forwarding, `fdb_n_learned 0`, `ra=0`,
    # and a station that joined at 15:33:22 and was gone by 15:33:40.
    #
    # The gateway lives in the `access-<tenant>` container, whose veth is
    # created by nixos-containers and enslaved by the renderer to the TENANT
    # bridge (`clients`), not to the AP bridge. Joining the two is host
    # policy, not renderer realization: the AP bridge is a host object that
    # nothing else knows about, so the host is what must connect it.
    #
    # The veth name carries a generated hash (`accc-cli-50f`), so it cannot be
    # written down in Nix. It is discovered from the container's netns instead:
    # the interface inside `access-clients` is the named end, and its peer on
    # the host is the veth to enslave.
    #
    # Separate unit from ap-planes on purpose. ap-planes must run early (the
    # BSS preStart waits on it) and knows nothing about containers; this unit
    # needs the containers up first, and failing to anchor must not fail the
    # bridge creation and take every BSS down with it. So it is `wants`-ed,
    # never a hard dependency, and it retries rather than giving up.

    # The containers this unit inspects. Listed in `after` ONLY.
    #
    # They must NOT also be in `wants`: `wants=` makes this unit PULL THEM IN,
    # so on a boot that does not otherwise define them (the base system has
    # just `tang`) systemd starts `container@access-clients` and friends and
    # they fail. Adding them there started the router's containers on a plain
    # prod boot -- ordering is what was wanted, activation was not.
    #
    # `after=` on a unit that is not actually started is harmless: it orders
    # if present, and does nothing otherwise. That is exactly the semantics
    # needed here.
    # TEST-SPECIALISATION ONLY.
    #
    # This unit exists to connect the AP planes to the *router trial's*
    # containers (`access-clients`, `access-clients-vpn`, `access-mgmt`). Those
    # containers are defined by `cobalt-router-new.nix`'s specialisation, NOT by
    # this host module -- but a specialisation is `base // delta`, so anything
    # written here also lands on the PROD boot. That is how a prod boot came to
    # start (and fail) router containers: the test path was leaking into prod.
    #
    # So the unit is gated on the containers it anchors actually existing in
    # the configuration being built. On a prod boot there is no `access-*`
    # container, the condition is false, and neither the unit nor anything it
    # pulls in is present. In the specialisation they exist and it is emitted.
    #
    # `cfg.planeAnchors != { }` is NOT a sufficient gate: that option has a
    # non-empty default, so it is always true, which is precisely why the unit
    # used to be emitted unconditionally.
    systemd.services.ap-plane-anchors = lib.mkIf (anchoredContainers != [ ]) {
      description = "Enslave tenant veths into the cobalt AP planes";
      wantedBy = [ "multi-user.target" ];
      after = [ "ap-planes.service" ] ++ map (v: "container@${lib.head (lib.splitString ":" v)}.service")
        (lib.attrValues cfg.planeAnchors);
      # `after` only. `wants` must NOT list these: `wants=` starts a unit, so it
      # made this service pull the containers in and start them on boots that
      # did not define them (see the gate above).
      wants = [ "ap-planes.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Containers come up late and may be recreated; anchor whenever they
        # appear rather than only once at boot.
        Restart = "on-failure";
        RestartSec = 15;
      };
      # `config.nix.package` gives `nix`, but the script calls
      # `nixos-container`, which lives in the system profile. Without it here
      # `host_veths_for`'s discovery subshell died with `command not found`,
      # its stderr was swallowed by `2>/dev/null`, it printed nothing, and
      # every plane reported "no veth ... found" -- which reads as a missing
      # veth and was not. The unit therefore never anchored anything, the
      # clients plane was left with no gateway (carrier UP, VAPs forwarding,
      # stations unable to get a route) and it failed forever on its restart
      # counter. Verified on s-nodus 2026-11-21: with this package on PATH the
      # unchanged script anchors all three planes and exits 0.
      path = [
        pkgs.iproute2
        pkgs.gnugrep
        pkgs.coreutils
        pkgs.gawk
        pkgs.nixos-container
        pkgs.systemd
        config.nix.package
      ];
      script = ''
        set -euo pipefail

        # The host-side name of a container's *tenant* veth.
        #
        # A veth pair is identified by the peer's **host** ifindex, which is
        # the `@ifN` suffix `ip -o link show` prints inside the container
        # (N is the ifindex of the host-side veth in the host netns).  Matching
        # host /sys/class/net/*/iflink against the container's local ifindex is
        # NOT the same fact: every container netns restarts ifindex at 1, so
        # many host veths have the same iflink and the old lookup picked
        # whichever came first in glob order.  Measured: it moved the test
        # tenant-client veth to ap-clients-vpn and treated Tang's veth as the
        # unlock gateway, leaving access-unlock unanchored.
        #
        # The interface NAME is not a usable discriminator either: an access
        # container holds at least two -- its upward uplink and its tenant veth
        # -- and the names do not follow one pattern (`clie`, `clients-vpn`,
        # `mgmt`, `access-mgmt`, ...).
        #
        # So read every interface's host peer ifindex from the container and
        # match the unique host veth whose own ifindex is that value.
        host_veths_for() {
          local ct="$1" host_idx cand
          local out
          # Do not swallow the error here. An empty result has two very
          # different causes -- the container has no such peer, or the command
          # to list its interfaces is not on PATH -- and they were
          # indistinguishable while this was `2>/dev/null`. The second one
          # silently disabled the whole unit.
          if ! out=$(nixos-container run "$ct" -- ${pkgs.iproute2}/bin/ip -o link show 2>&1); then
            echo "ap-plane-anchors: cannot list interfaces of $ct: $out" >&2
            return 1
          fi
          printf '%s\n' "$out" \
            | sed -n 's/^[0-9]\{1,\}: [^@]*@if\([0-9]\{1,\}\):.*/\1/p' \
            | while read -r host_idx; do
                for cand in /sys/class/net/*; do
                  [ -r "$cand/ifindex" ] || continue
                  [ "$(cat "$cand/ifindex" 2>/dev/null)" = "$host_idx" ] || continue
                  basename "$cand"
                done
              done
        }

        # The tenant veth is the one the renderer enslaved to the tenant plane
        # (`clients`, `clients-vpn`, `mgmt`), or one this unit has already moved
        # to the AP plane. An uplink veth is also a bridge port, but on a transit
        # bridge, so requiring membership of one of those two is what tells them
        # apart.
        #
        # The AP bridge must be included, because this unit MOVES the veth: once
        # anchored it is no longer on the tenant bridge, so a lookup restricted
        # to the tenant bridge finds nothing on the next run and the unit exits
        # non-zero forever. That is a unit that succeeds once and then reports
        # failure for the rest of its life.
        tenant_veth() {
          local ct="$1" tenant_br="$2" ap_br="$3" cand m
          for cand in $(host_veths_for "$ct"); do
            m=$(ip -d link show "$cand" 2>/dev/null \
                  | sed -n 's/.* master \([^ ]*\) .*/\1/p' | head -1)
            if [ "$m" = "$tenant_br" ] || [ "$m" = "$ap_br" ]; then
              echo "$cand"; return 0
            fi
          done
          return 1
        }

        # Stop networkd from putting the veth back on the renderer's tenant
        # bridge. The renderer emits 40-<veth>.network with Bridge=<tenant_br>;
        # networkd re-applies it on the next carrier event and silently undoes
        # the anchor (measured 2026-12-17: ap-plane-anchors moved accc-cli-50f
        # to vlan30 and networkd returned it to clients). Removing only the
        # matching .network file and reloading networkd leaves the link
        # unmanaged so the AP-plane attachment is the one that persists.
        unmanage_networkd() {
          local veth="$1" f removed=0
          for f in /etc/systemd/network/*.network; do
            [ -e "$f" ] || continue
            if grep -qE "^[[:space:]]*Name=''${veth}[[:space:]]*$" "$f"; then
              rm -f "$f"
              removed=1
            fi
          done
          if [ "$removed" = 1 ]; then
            networkctl reload || true
          fi
        }

        # One pass per plane. Nothing is waited for here: if a container is not
        # up yet the unit exits non-zero and `Restart` retries, which is what
        # this service is for. A sleep loop would only hide the same fact.
        #
        # Input lines are `<ap bridge>=<container>:<tenant bridge>`, because the
        # AP bridge and the tenant bridge are different names for the same
        # plane (`vlan30` vs `clients`, `ap-mgmt` vs `mgmt`).
        # Connect two Linux bridges with a veth pair when the tenant bridge and
        # the AP bridge are different devices.  Moved to a helper so the unit is
        # idempotent across restarts and so the same bridge is never linked to
        # itself.  The link is L2-only: both ends stay up and enslaved, no
        # addresses are configured on them.
        link_bridges() {
          local tenant_br="$1" ap_br="$2" idx="$3"
          local l0="apb''${idx}" l1="apb''${idx}p" cur0 cur1
          if ! ip link show "$l0" >/dev/null 2>&1; then
            ip link add "$l0" type veth peer name "$l1"
          fi
          if ! ip link show "$l1" >/dev/null 2>&1; then
            ip link show "$l0" >/dev/null 2>&1 && ip link del "$l0" || true
            ip link add "$l0" type veth peer name "$l1"
          fi
          cur0=$(ip -d link show "$l0" | sed -n 's/.* master \([^ ]*\) .*/\1/p' | head -1)
          cur1=$(ip -d link show "$l1" | sed -n 's/.* master \([^ ]*\) .*/\1/p' | head -1)
          [ "$cur0" = "$ap_br" ] || ip link set "$l0" master "$ap_br"
          [ "$cur1" = "$tenant_br" ] || ip link set "$l1" master "$tenant_br"
          ip link set "$l0" up
          ip link set "$l1" up
          echo "ap-plane-anchors: linked $tenant_br <-> $ap_br ($l0/$l1)"
        }

        missing=0
        idx=0
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          idx=$((idx + 1))
          br=''${line%%=*}
          rest=''${line#*=}
          ct=''${rest%%:*}
          tenant_br=''${rest#*:}
          ip link show "$br" >/dev/null 2>&1 \
            || { echo "ap-plane-anchors: $br does not exist" >&2; missing=1; continue; }
          ip link show "$tenant_br" >/dev/null 2>&1 \
            || { echo "ap-plane-anchors: $br: tenant bridge $tenant_br does not exist" >&2; missing=1; continue; }

          if [ "$tenant_br" = "$br" ]; then
            # Same Linux bridge: the renderer attached the tenant veth to it;
            # keep that attachment and only verify it is still the anchor.
            if ! veth=$(tenant_veth "$ct" "$tenant_br" "$br"); then
              echo "ap-plane-anchors: $br: no veth of $ct found on $tenant_br" >&2
              missing=1
              continue
            fi
            if ip -d link show "$veth" | grep -q " master $br "; then
              echo "ap-plane-anchors: $br already anchored by $veth"
              continue
            fi
            unmanage_networkd "$veth"
            ip link set "$veth" master "$br"
            echo "ap-plane-anchors: $veth -> $br"
          else
            # Different devices: join them with a veth pair instead of moving
            # the tenant veth.  Moving the tenant veth off its renderer bridge
            # disconnected every wired client on that bridge while fixing only
            # Wi-Fi; a bridge-to-bridge link keeps both media on one L2 domain.
            link_bridges "$tenant_br" "$br" "$idx"
          fi
        done <<< ${lib.escapeShellArg (
             lib.concatStringsSep "\n"
               (lib.mapAttrsToList (br: v: "${br}=${v}") cfg.planeAnchors))}

        exit "$missing"
      '';
    };
  };
}
