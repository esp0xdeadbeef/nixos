{ lib, config, ... }:
let
  cfg = config.local.laptop.monitorLayouts;

  # Serial-derived selectors: stable across DP/HDMI/dock connector names and
  # EDID transport differences, so the same monitors keep their layout anywhere.
  samsungLu28r55Desk = {
    left = "samsung:lu28r55:f23519db73329d63";
    right = "samsung:lu28r55:f238aadb7335c99d";
    internal = "eDP-1";
  };

in
{
  options.local.laptop.monitorLayouts.samsungLu28r55Desk = {
    enable = lib.mkEnableOption "the shared Samsung LU28R55 dual-monitor desk layout";

    left = lib.mkOption {
      type = lib.types.str;
      default = samsungLu28r55Desk.left;
      description = "Selector for the left Samsung LU28R55 monitor.";
    };

    right = lib.mkOption {
      type = lib.types.str;
      default = samsungLu28r55Desk.right;
      description = "Selector for the right Samsung LU28R55 monitor.";
    };

    internal = lib.mkOption {
      type = lib.types.str;
      default = samsungLu28r55Desk.internal;
      description = "Selector for the internal laptop panel.";
    };

    dpi = lib.mkOption {
      type = lib.types.ints.positive;
      default = 96;
      description = "Fixed Xft DPI for this monitor layout.";
    };

    rate = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 30;
      description = "Optional refresh rate passed to xlayoutdisplay.";
    };

    targetResolution = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "2560x1440";
      example = null;
      description = "Optional logical size target for outputs larger than this resolution.";
    };

    externalScale = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "1x1";
      description = "Optional manual scale applied to both external Samsung LU28R55 monitors.";
    };

    internalScale = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "0.666667x0.666667";
      description = "Optional manual scale applied to the internal eDP-1 panel.";
    };

    externalMaxResolution = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "2560x1440";
      description = "Optional maximum mode for external outputs when a host cannot drive the shared monitors at their native mode.";
    };
  };

  config = lib.mkIf cfg.samsungLu28r55Desk.enable {
    local.laptop.displayLayout = {
      outputs = [
        {
          selector = cfg.samsungLu28r55Desk.left;
          scale = cfg.samsungLu28r55Desk.externalScale;
          maxResolution = cfg.samsungLu28r55Desk.externalMaxResolution;
        }
        {
          selector = cfg.samsungLu28r55Desk.right;
          scale = cfg.samsungLu28r55Desk.externalScale;
          maxResolution = cfg.samsungLu28r55Desk.externalMaxResolution;
        }
        {
          selector = cfg.samsungLu28r55Desk.internal;
          scale = cfg.samsungLu28r55Desk.internalScale;
        }
      ];
      primary = cfg.samsungLu28r55Desk.left;
      targetResolution = cfg.samsungLu28r55Desk.targetResolution;
      dpi = cfg.samsungLu28r55Desk.dpi;
      rate = cfg.samsungLu28r55Desk.rate;
      maxResolution = cfg.samsungLu28r55Desk.externalMaxResolution;
    };
  };
}
