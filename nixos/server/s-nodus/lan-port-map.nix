{ lib }:

# Physical Ethernet port map for s-nodus (Banana Pi BPI-R4 Pro 4E).
#
# VERIFIED against the vendor (BPI-SINOVOIP) datasheet "On board Ethernet" for
# the 4E and the vendor GettingStarted port descriptions:
#
#   1x 2.5G RJ45 WAN (combo with 10G SFP+ WAN)      -> gmac1
#   2x 1G RJ45 LAN                                   -> internal switch port 0, 2
#   4x 2.5G RJ45 LAN                                 -> MxL86252 ports 0..3
#   1x 1G LAN (FPC Connector, needs an adapter)      -> internal switch port 3
#   1x 10G SFP+ LAN                                  -> MxL86252 SerDes port 6
#   1x 10G SFP+ WAN (combo)                          -> gmac1 USXGMII1
#
# Vendor GettingStarted: "The 1G RJ45 of BPI-R4Pro is connected to Port0 of the
# internal switch of MT7988A" and "The 1G ETH FPC connector of BPI-R4Pro is
# connected to Port3 of the internal switch of MT7988A".  The second 1G RJ45
# LAN jack (datasheet) is internal switch port 2.  Internal switch port 1 has
# NO connector at all (the vendor 4E DTS deletes port@1 and keeps only its
# PHY/LED), so we never expose it as a netdev.
#
# The DT stanzas below are SOURCED FROM the vendor's own board DTS (open source,
# SPDX GPL-2.0 OR MIT):
#   BPI-SINOVOIP/BPI-R4PRO-4E-OPENWRT-V24.10.0-Master-Devel
#   commit d876c3d6, target/linux/mediatek/files-6.6/arch/arm64/boot/dts/
#   mediatek/mt7988a-bananapi-bpi-r4-pro-4e.dts
# and copied here so the port map cannot drift from the hardware.  Only the
# minimal adaptations required to build against the MAINLINE kernel tree we run
# are applied; each is marked `[mainline]` and is a mechanism change, not a
# change of meaning:
#
#   * compatible "mxl,86252" -> "maxlinear,mxl86252" (mainline driver's
#     of_device_id, drivers/net/dsa/mxl862xx/mxl862xx.c).
#   * the switch's `dsa-tag-protocol = "mxl862_8021q"` is dropped: mainline
#     uses its own tag protocol name ("mxl862xx") and provisions it by default
#     for this driver, so forcing the vendor string would fail to resolve.
#   * `&switch { ports { /delete-node/ port@1; } }` is dropped: fdtoverlay does
#     not implement /delete-node/, and the mainline board dtsi already leaves
#     gsw_port1 `status = "disabled"`, so port@1 stays non-existent either way.
#   * the `gbeN_led0_pins` group nodes are added here because the mainline board
#     dtsi only defines `gbe0_led0_pins`; the SoC pinctrl driver already knows
#     the `gbeN_led0` pin groups (pins 64..67).
#
# Role meanings (realization mechanics, no network meaning; FS-176/FS-187):
#   trunk      -> renderer-owned 802.1Q trunk uplink (mxl_lan0 -> br-lan-trunk)
#   access     -> untagged access jack bound to its rendered bridge (vlan30/iot)
#   management -> inert jack; host management uses rendered mgmt (VLAN 10)
#   unused     -> realized as a plain DT-enabled netdev, not bridged
let
  # Management jack: MT7988 internal switch port 0, labelled `lan5` by the
  # mainline board dtsi (the vendor/OpenWrt name for the same jack is `lan0`).
  mgmtLabel = "lan5";

  # Internal switch jacks (1G).  This board is an 8X population: the internal
  # MT7988 switch has exactly ONE jack, port 0 (`lan5`, management).  Ports 1, 2
  # and 3 each have a PHY/LED but NO connector, so they must never be exposed as
  # netdevs -- declaring them here produced /etc/systemd/network/10-lan2.network
  # and 10-lan3.network rules matching nothing, on every boot.
  #
  # Verified against ./dtb/mt7988a-bananapi-bpi-r4-pro-4e-sd.dts, which is the
  # tree this board actually boots: switch ports 1, 2 and 3 are all
  # `status = "disabled"`, and only port 0 carries a label.  Confirmed on the
  # running host: `ls /sys/class/net` has lan5 but no lan2/lan3.
  #
  # The cobalt trunk and access roles are carried on the 2.5G MxL jacks (see
  # mxlPorts), so the internal switch contributes only the management jack.
  #
  #   switchPort = switch port index (port@N / ethernet-phy@N on &switch)
  #   label      = the netdev name the kernel gives it (IFNAMSIZ <= 15)
  #   role       = how cobalt-bridges.nix wires it
  internalPorts = [ ];

  # Internal switch port 1 has a PHY/LED but no connector; keep the LED alive
  # and leave the port disabled (mainline's board dtsi already does).
  ledOnlyPhyPorts = [ 1 ];

  # MxL86252 copper jacks.
  #
  # [mainline] mainline's mxl862xx DSA driver uses its OWN port numbering, which
  # differs from the vendor/OpenWrt binding: port 0 is the *microcontroller*
  # port (normally disabled), ports 1..8 are the PHYs, and the SerDes are
  # ports 9..16 (MXL862XX_FIRST_SERDES_PORT = 9, 4 slots; port 9 = SerDes slot 0,
  # port 13 = slot 1).  The vendor DTS numbers the copper jacks port@0..3 (so
  # mainline treats the vendor's port@0 as the microcontroller port and its
  # SPTAG setup fails with -E22 -> mxl_lan0 never appears), and puts the CPU on
  # reg=8 / the SFP on reg=12 (mainline expects those at port 9 / port 13).
  #
  #   DSA port = mainline port index (node name + reg)
  #   phyAddr  = MDIO address of the port's PHY (vendor: 0..3)
  #   label    = netdev name
  #   role     = how cobalt-bridges.nix wires it
  #
  # The four 2.5G jacks are the real cobalt-facing ports: the trunk (tagged
  # VLAN 30) is on mxl_lan0 (verified on the wire: it carries tagged VLANs
  # 20/30/31/50/51/90).  The untagged access jacks are mxl_lan1 and mxl_lan2,
  # both on cobalt-iot (VLAN 50); mxl_lan3 is a cobalt-clients access port.
  #
  # mxl_lan1 and mxl_lan2 are the IoT drops (cobalt-iot, VLAN 50) rather than
  # cobalt-clients because VLAN 30 is shared with THIS host's own management
  # address (10.2.30.100) and the AP client BSSes, and its DHCP pool starts at
  # 10.2.30.100 -- i.e. the same address this host holds.  cobalt-iot is a
  # separate tenant with its own prefix (10.2.50.0/24) that is also granted
  # allowTenantToWan (prio 120), so IoT devices still get Internet egress.
  #
  # mxl_lan3 is deliberately a cobalt-clients port (VLAN 30), the same untagged
  # segment the AP clients use.
  #
  #   vlan = the untagged VLAN the jack terminates into (access role only)
  mxlPorts = [
    { port = 1; phyAddr = 0; label = "mxl_lan0"; role = "trunk"; }
    { port = 2; phyAddr = 1; label = "mxl_lan1"; role = "access"; vlan = 50; }
    { port = 3; phyAddr = 2; label = "mxl_lan2"; role = "access"; vlan = 50; }
    { port = 4; phyAddr = 3; label = "mxl_lan3"; role = "access"; vlan = 30; }
  ];

  # MxL SerDes ports (mainline numbering): port 9 = CPU (USXGMII0 -> gmac2),
  # port 13 = USXGMII1 -> the sfp1 cage.
  mxlCpuPort = 9;
  mxlSfpPort = 13;

  # SoC pinctrl group names for the switch-PHY LEDs (vendor mt7988a.dtsi).
  ledPinGroup = n: "gbe${toString n}_led0_pins";
  ledPinNode = n: "gbe${toString n}-led0-pins";

  # ---- vendored + adapted vendor node text ------------------------------------
  #
  # MxL86252 (vendor switch@16 stanza), with the two [mainline] edits applied.
  mxlStanza = ''
    &mdio_bus {
      switch@16 {
        compatible = "maxlinear,mxl86252"; /* [mainline] was "mxl,86252" */
        reg = <16>;
        dsa,member = <0 0>;
        status = "okay";

        ports {
          #address-cells = <1>;
          #size-cells = <0>;

    ${lib.concatMapStrings (p: ''
          port@${toString p.port} {
            reg = <${toString p.port}>;
            label = "${p.label}";
            phy-handle = <&switchphy${toString p.phyAddr}>;
            phy-mode = "internal";
            status = "okay";
          };
    '') mxlPorts}
          port@${toString mxlCpuPort} {
            reg = <${toString mxlCpuPort}>;
            label = "cpu";
            phy-mode = "usxgmii";
            ethernet = <&gmac2>;
            /* [mainline] dsa-tag-protocol dropped (driver default "mxl862xx") */

            fixed-link {
              speed = <10000>;
              full-duplex;
            };
          };

          port@${toString mxlSfpPort} {
            reg = <${toString mxlSfpPort}>;
            label = "mxl_lan5";
            /* [mainline] the vendor DTS uses phy-mode = "10gbase-r" +
               managed = "in-band-status", but mainline's mxl862xx PCS
               reports LINK_INBAND_DISABLE for PHY_INTERFACE_MODE_10GBASER,
               which makes DSA's in-band validation fail (-EINVAL).  USXGMII
               reports LINK_INBAND_ENABLE, so use usxgmii for the SFP SerDes
               (also what the CPU port side of the XPCS uses).  DSA requires
               one of phy-handle / fixed-link / managed on a user port; the
               SFP has no PHY, so managed = "in-band-status" is the
               appropriate one. */
            phy-mode = "usxgmii";
            managed = "in-band-status";
            sfp = <&sfp1>;
            status = "okay";
          };
        };

        mdio {
          #address-cells = <1>;
          #size-cells = <0>;

    ${lib.concatMapStrings (p: ''
          switchphy${toString p.phyAddr}: switchphy@${toString p.phyAddr} {
            reg = <${toString p.phyAddr}>;
          };
    '') mxlPorts}
        };
      };
    };
  '';

  # Base-DTS fragment: emitted after `#include` of the mainline board dtsi,
  # inside the same compilation unit, so labels resolve against the SoC tree.
  baseFragment = ''
    /* LED pin groups for switch PHYs 1..3 (board dtsi only defines PHY0). */
    &pio {
    ${lib.concatMapStrings (n: ''
      ${ledPinGroup n}: ${ledPinNode n} {
        mux {
          function = "led";
          groups = "gbe${toString n}_led0";
        };
      };
    '') ([ 1 2 3 ])}
    };

    /* Internal switch: enable the jacks that exist (2 and 3). */
    ${lib.concatMapStrings (p: ''
      &gsw_phy${toString p.switchPort} {
        status = "okay";
        pinctrl-names = "gbe-led";
        pinctrl-0 = <&${ledPinGroup p.switchPort}>;
      };
      &gsw_port${toString p.switchPort} {
        status = "okay";
        label = "${p.label}";
      };
    '') internalPorts}

    /* Internal switch port 1 has a PHY/LED but no jack on the 4E: keep the LED
       alive and leave the port disabled (mainline default), so no fake netdev
       appears.  The vendor's /delete-node/ port@1 is not needed on mainline. */
    &gsw_phy1 {
      status = "okay";
      pinctrl-names = "gbe-led";
      pinctrl-0 = <&gbe1_led0_pins>;
    };

    ${mxlStanza}

    /* gmac2 is the MxL86252 CPU conduit: mainline's mtk_soc_eth requires a
       phy-mode on every enabled MAC, and the vendor board DTS gives gmac2
       `phy-mode = "10gbase-r"` + a 10G fixed-link.  Without this the whole
       mtk_soc_eth probe fails with -EINVAL ("incorrect phy-mode") and the
       board boots with NO ethernet at all. */
    &gmac2 {
      phy-mode = "10gbase-r";
      phy-connection-type = "10gbase-r";
      status = "okay";
      fixed-link {
        speed = <10000>;
        full-duplex;
      };
    };

    /* gmac1 is the 2.5G RJ45/10G SFP+ WAN combo.  The host does not need it
       (the cobalt VM owns WAN), and mainline cannot enable it without a
       phy-mode/PHY the way the vendor kernel can -- so leave it disabled. */
  '';
in
{
  # Consumed by ./dtb.nix (baseFragment) and ./cobalt-bridges.nix (roles).
  inherit internalPorts mxlPorts mgmtLabel baseFragment;

  # Every cobalt-owned netdev with its role:
  #   lan5 -> management,
  #   mxl_lan0 -> trunk,
  #   mxl_lan1 -> access VLAN 50 (cobalt-iot),
  #   mxl_lan2 -> access VLAN 50 (cobalt-iot),
  #   mxl_lan3 -> access VLAN 30 (cobalt-clients).
  ports = internalPorts ++ mxlPorts;
}
