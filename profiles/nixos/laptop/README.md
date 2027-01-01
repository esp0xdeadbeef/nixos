# Laptop Thunderbolt docks

All laptop hosts import `profiles.nixos.laptop.default`. The profile enables:

- `services.hardware.bolt.enable = true`
- `services.fwupd.enable = true`

This is the default setup for Thunderbolt/USB4 docks such as the Lenovo
ThinkPad Thunderbolt 4 Dock.

## First use

Connect the dock, then inspect it:

```bash
boltctl list
```

If the dock is present but not authorized:

```bash
sudo boltctl authorize <uuid>
sudo boltctl enroll <uuid>
```

After enrollment, reconnect or power-cycle the dock and check for ethernet:

```bash
nmcli device status
ip -br link
```

## Troubleshooting

If the dock appears but ethernet does not, check whether the dock exposes an
ethernet device at all:

```bash
lsusb
lspci -nn | grep -Ei 'ethernet|network'
journalctl -b -k | grep -Ei 'thunderbolt|r815|r816|cdc_ether|usbnet|ethernet'
```

For Lenovo ThinkPad Thunderbolt 4 Dock / 40B0, common causes are:

- the dock is not authorized in `bolt`
- dock firmware is stale
- laptop BIOS/UEFI Thunderbolt settings block PCIe tunneling or user
  authorization
- the dock needs a full power-cycle after firmware or Secure Boot changes
- the wrong USB-C/TB port or cable is used

Firmware update flow:

```bash
fwupdmgr get-devices
fwupdmgr refresh
fwupdmgr get-updates
sudo fwupdmgr update
```

Do not use `Restore Factory Keys` in firmware when Secure Boot is already
managed by `sbctl`; that replaces the enrolled local keys.

## Display layout

Laptops configure their outputs through `local.laptop.displayLayout.outputs`
(left to right). Outputs that are not listed keep the compositor defaults.

- X11/i3 applies the layout through the patched `xlayoutdisplay`.
- Wayland/Sway applies it through `swaymsg` output commands and reacts to
  Sway output events; X11 reacts to DRM udev events.
- The helper is started from the generated i3/sway autostart, so the Xorg
  backend runs in an i3 session and the Sway backend runs in a Sway session.

List the connected connectors and stable selectors with:

```bash
display-layout selectors
```

Use the model+serial selector as the default in a host's
`local.laptop.displayLayout` configuration: it hashes the monitor serial and is
stable when the connector name (DP-1/DP-7/HDMI) or EDID transport changes. A
connector name or `edid:<fnv64>` hash is only a fallback. Test Sway commands
without applying them with `display-layout --backend sway --dry-run`.

Xorg can expose the same MST monitor under a completely different connector
name than Sway (for example `DP-2-1-6` in Xorg versus `DP-7` in Sway). The
serial selector is resolved from the monitor EDID in both backends, so the
position does not depend on those names. The watchers reapply the layout after
Sway output events and DRM udev events, respectively.
