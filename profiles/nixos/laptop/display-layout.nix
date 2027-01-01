{ lib, config, pkgs, ... }:
let
  cfg = config.local.laptop.displayLayout;

  layoutConfig = pkgs.writeText "display-layout.json" (builtins.toJSON {
    outputs = map
      (output: {
        inherit (output) selector scale maxResolution;
      })
      cfg.outputs;
    inherit (cfg)
      primary
      targetResolution
      dpi
      rate
      maxResolution
      debounceSeconds
      stabilitySamples
      stabilityIntervalSeconds
      stabilityTimeoutSeconds
      ;
  });

  layoutScript = pkgs.writeText "display-layout.py" ''
    import argparse
    import json
    import os
    import re
    import select
    import subprocess
    import sys
    import tempfile
    import time
    from pathlib import Path

    CONFIG_PATH = os.environ["DISPLAY_LAYOUT_CONFIG"]
    MANUFACTURERS = {
        "SAM": "samsung",
        "DEL": "dell",
        "GSM": "lg",
        "ACR": "acer",
        "APP": "apple",
        "BNQ": "benq",
        "HWP": "hp",
        "LEN": "lenovo",
        "PHL": "philips",
        "SNY": "sony",
    }


    def load_config():
        with open(CONFIG_PATH, encoding="utf-8") as handle:
            return json.load(handle)


    def fnv64_hex(data):
        value = 14695981039346656037
        for byte in data:
            value ^= byte
            value = (value * 1099511628211) & 0xFFFFFFFFFFFFFFFF
        return format(value, "016x")


    def normalize(value):
        return "".join(ch for ch in value.lower() if ch.isalnum())


    def edid_info(data):
        if len(data) < 128:
            return None

        raw = (data[8] << 8) | data[9]
        manufacturer = "".join(
            chr(ord("A") + ((raw >> shift) & 0x1F) - 1)
            for shift in (10, 5, 0)
        )
        descriptors = {}
        for offset in range(54, 126, 18):
            if data[offset : offset + 3] != b"\x00\x00\x00":
                continue
            tag = data[offset + 3]
            if tag not in (0xFC, 0xFF):
                continue
            text = data[offset + 5 : offset + 18].split(b"\x00", 1)[0]
            text = text.split(b"\n", 1)[0].decode("latin1", "replace")
            descriptors[tag] = text

        vendor = MANUFACTURERS.get(manufacturer, normalize(manufacturer))
        model = normalize(descriptors.get(0xFC, ""))
        model_selector = f"{vendor}:{model}" if model else vendor
        serial = normalize(descriptors.get(0xFF, ""))
        unique_selector = (
            f"{model_selector}:{fnv64_hex(serial.encode())}"
            if serial
            else model_selector
        )
        return {
            "edid": f"edid:{fnv64_hex(data)}",
            "model": model_selector,
            "unique": unique_selector,
        }


    def read_drm_connectors():
        connectors = {}
        for connector in sorted(Path("/sys/class/drm").glob("card*-*")):
            status_path = connector / "status"
            if not status_path.exists():
                continue
            name = connector.name.split("-", 1)[1]
            try:
                status = status_path.read_text().strip()
            except OSError:
                continue
            edid = b""
            if status == "connected":
                try:
                    edid = (connector / "edid").read_bytes()
                except OSError:
                    pass
            if name in connectors and connectors[name]["status"] == "connected":
                continue
            connectors[name] = {
                "name": name,
                "status": status,
                "path": connector,
                "edid": edid,
                "info": edid_info(edid) if edid else None,
            }
        return connectors


    def match_selector(selector, output, connector):
        wanted = selector.lower()
        if wanted == output["name"].lower():
            return True
        if not connector or connector["status"] != "connected" or not connector["info"]:
            return False
        info = connector["info"]
        return wanted in (
            info["edid"].lower(),
            info["model"].lower(),
            info["unique"].lower(),
        )


    def parse_size(value):
        match = re.fullmatch(r"([0-9]+)x([0-9]+)", value)
        if not match:
            return None
        return int(match.group(1)), int(match.group(2))


    def parse_scale(value):
        match = re.fullmatch(
            r"([0-9]+(?:\.[0-9]+)?)x([0-9]+(?:\.[0-9]+)?)", value
        )
        if not match:
            return None
        return float(match.group(1)), float(match.group(2))


    def format_scale(value):
        text = f"{value:.6f}".rstrip("0").rstrip(".")
        return text or "0"


    def swaymsg(*args, capture=False):
        result = subprocess.run(
            ["swaymsg", *args],
            text=True,
            stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
            stderr=subprocess.PIPE if capture else None,
        )
        if result.returncode != 0:
            raise RuntimeError((result.stderr or "swaymsg failed").strip())
        return result.stdout if capture else None


    def get_sway_outputs():
        result = subprocess.run(
            ["swaymsg", "-t", "get_outputs", "-r"],
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            raise RuntimeError((result.stderr or "swaymsg get_outputs failed").strip())
        return json.loads(result.stdout)


    def choose_mode(entry, cfg, output):
        current = output.get("current_mode")
        if not entry.get("maxResolution") and not cfg.get("rate"):
            if current:
                return (
                    current["width"],
                    current["height"],
                    current.get("refresh", 0),
                )

        modes = output.get("modes") or []
        if entry.get("maxResolution"):
            max_size = parse_size(entry["maxResolution"])
            if max_size:
                capped = [
                    mode
                    for mode in modes
                    if mode["width"] <= max_size[0] and mode["height"] <= max_size[1]
                ]
                if capped:
                    modes = capped
        if not modes:
            if current:
                return (
                    current["width"],
                    current["height"],
                    current.get("refresh", 0),
                )
            return None

        rate = cfg.get("rate")
        if rate:
            modes = sorted(
                modes,
                key=lambda mode: (
                    abs(mode["refresh"] / 1000.0 - rate),
                    -(mode["width"] * mode["height"]),
                    -mode["refresh"],
                ),
            )
        else:
            modes = sorted(
                modes,
                key=lambda mode: (mode["width"] * mode["height"], mode["refresh"]),
                reverse=True,
            )
        mode = modes[0]
        return mode["width"], mode["height"], mode.get("refresh", 0)


    def desired_sway_scale(entry, cfg, width, height, output):
        factor = None
        if entry.get("scale"):
            parsed = parse_scale(entry["scale"])
            if parsed:
                scale_x, scale_y = parsed
                if abs(scale_x - scale_y) > 0.000001:
                    print(
                        f"display-layout: non-uniform scale {entry['scale']} ignored",
                        file=sys.stderr,
                    )
                else:
                    factor = scale_x
        elif cfg.get("targetResolution"):
            target = parse_size(cfg["targetResolution"])
            if target:
                factor = min(target[0] / width, target[1] / height)
                if factor >= 1.0:
                    factor = 1.0

        if factor is not None:
            if factor <= 0:
                return float(output.get("scale", 1.0))
            return 1.0 / factor
        return float(output.get("scale", 1.0))


    def apply_sway(cfg, dry_run=False):
        outputs = get_sway_outputs()
        connectors = read_drm_connectors()
        used = set()
        plan = []
        for entry in cfg.get("outputs", []):
            matches = [
                output
                for output in outputs
                if output["name"] not in used
                and match_selector(
                    entry["selector"], output, connectors.get(output["name"])
                )
            ]
            if not matches:
                continue
            output = matches[0]
            used.add(output["name"])
            mode = choose_mode(entry, cfg, output)
            if not mode:
                continue
            width, height, _ = mode
            scale = desired_sway_scale(entry, cfg, width, height, output)
            plan.append((output, entry, width, height, format_scale(scale)))

        for output, entry, width, height, scale_text in plan:
            current = output.get("current_mode") or {}
            mode_text = f"{width}x{height}"
            if cfg.get("rate"):
                mode_text += f"@{cfg['rate']}Hz"
            if (
                current.get("width") != width
                or current.get("height") != height
                or cfg.get("rate")
            ):
                if dry_run:
                    print(f"output {output['name']} mode {mode_text}")
                else:
                    swaymsg("output", output["name"], "mode", mode_text)
            if abs(float(scale_text) - float(output.get("scale", 1.0))) > 0.000001:
                if dry_run:
                    print(f"output {output['name']} scale {scale_text}")
                else:
                    swaymsg("output", output["name"], "scale", scale_text)

        if dry_run:
            sizes = {
                output["name"]: (
                    int(width / float(scale_text)),
                    int(height / float(scale_text)),
                )
                for output, entry, width, height, scale_text in plan
            }
        else:
            refreshed = {output["name"]: output for output in get_sway_outputs()}
            sizes = {
                output["name"]: (
                    refreshed[output["name"]]["rect"]["width"],
                    refreshed[output["name"]]["rect"]["height"],
                )
                for output, entry, width, height, scale_text in plan
            }

        x = 0
        for output, entry, width, height, scale_text in plan:
            logical_width, _ = sizes[output["name"]]
            current_x = output.get("rect", {}).get("x", 0)
            current_y = output.get("rect", {}).get("y", 0)
            if current_x != x or current_y != 0:
                if dry_run:
                    print(f"output {output['name']} position {x} 0")
                else:
                    swaymsg("output", output["name"], "position", str(x), "0")
            x += logical_width


    def xlayout_lines(cfg):
        lines = [
            "wait=0",
            f"dpi={cfg.get('dpi', 96)}",
        ]
        if cfg.get("primary"):
            lines.append(f"primary={cfg['primary']}")
        for entry in cfg.get("outputs", []):
            lines.append(f"order={entry['selector']}")
        if cfg.get("targetResolution"):
            lines.append(f"target-resolution={cfg['targetResolution']}")
        if cfg.get("rate"):
            lines.append(f"rate={cfg['rate']}")
        for entry in cfg.get("outputs", []):
            if entry.get("scale"):
                lines.append(f"scale={entry['selector']}={entry['scale']}")
        if cfg.get("maxResolution"):
            lines.append(f"max-resolution={cfg['maxResolution']}")
        return "\n".join(lines) + "\n"


    def apply_xorg(cfg, dry_run=False):
        config_text = xlayout_lines(cfg)
        if dry_run:
            print(config_text, end="")
            return
        runtime_dir = os.environ.get("XDG_RUNTIME_DIR") or "/tmp"
        with tempfile.TemporaryDirectory(
            prefix="display-layout.", dir=runtime_dir
        ) as home:
            Path(home, ".xlayoutdisplay").write_text(config_text, encoding="utf-8")
            env = os.environ.copy()
            env["HOME"] = home
            subprocess.run(
                ["xlayoutdisplay", "--noop", "-w", "0"],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            subprocess.run(["xlayoutdisplay", "-w", "0"], env=env)


    def snapshot_drm():
        import hashlib

        entries = []
        for connector in sorted(Path("/sys/class/drm").glob("card*-*")):
            if not (connector / "status").exists():
                continue
            try:
                status = (connector / "status").read_text().strip()
                enabled = (connector / "enabled").read_text().strip()
            except OSError:
                continue
            modes = 0
            modes_path = connector / "modes"
            if modes_path.exists():
                try:
                    modes = len(modes_path.read_text().splitlines())
                except OSError:
                    pass
            edid_hash = "none"
            edid_path = connector / "edid"
            try:
                if edid_path.exists() and edid_path.stat().st_size > 0:
                    edid_hash = hashlib.sha256(edid_path.read_bytes()).hexdigest()
            except OSError:
                pass
            entries.append(f"{connector.name} {status} {enabled} {modes} {edid_hash}")
        return "\n".join(entries)


    def wait_for_stable_drm(cfg):
        last = None
        stable = 0
        deadline = time.monotonic() + cfg.get("stabilityTimeoutSeconds", 20)
        while time.monotonic() <= deadline:
            subprocess.run(
                ["udevadm", "settle", "--timeout=3"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            current = snapshot_drm()
            if current and current == last:
                stable += 1
            else:
                stable = 1
                last = current
            if stable >= cfg.get("stabilitySamples", 3):
                return True
            time.sleep(cfg.get("stabilityIntervalSeconds", 1))
        print(
            "display-layout: DRM display topology did not stabilize; skipping apply.",
            file=sys.stderr,
        )
        return False


    def apply_backend(backend, cfg, dry_run=False, stabilize=False):
        if backend == "xorg":
            if stabilize and not dry_run and not wait_for_stable_drm(cfg):
                return
            apply_xorg(cfg, dry_run)
        elif backend == "sway":
            apply_sway(cfg, dry_run)
        else:
            raise RuntimeError(f"unknown backend: {backend}")


    def resolve_backend(backend):
        if backend != "auto":
            return backend
        if os.environ.get("SWAYSOCK"):
            return "sway"
        if os.environ.get("DISPLAY"):
            return "xorg"
        raise RuntimeError("no Wayland or X11 session detected")


    def watch(backend, cfg):
        def run_apply():
            try:
                apply_backend(backend, cfg, stabilize=(backend == "xorg"))
            except Exception as exc:
                print(f"display-layout: {exc}", file=sys.stderr)

        run_apply()
        if backend == "sway":
            command = [
                "swaymsg",
                "-m",
                "-t",
                "subscribe",
                '["output"]',
            ]
        else:
            command = [
                "udevadm",
                "monitor",
                "--kernel",
                "--udev",
                "--subsystem-match=drm",
            ]
        process = subprocess.Popen(
            command,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        )
        try:
            while True:
                readable, _, _ = select.select([process.stdout], [], [], None)
                if not readable:
                    continue
                if not os.read(process.stdout.fileno(), 4096):
                    break
                debounce = max(float(cfg.get("debounceSeconds", 1)), 0.0)
                while True:
                    readable, _, _ = select.select(
                        [process.stdout], [], [], debounce
                    )
                    if not readable:
                        break
                    if not os.read(process.stdout.fileno(), 4096):
                        break
                run_apply()
        finally:
            process.terminate()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()


    def print_selectors():
        for name, connector in sorted(read_drm_connectors().items()):
            if connector["status"] != "connected":
                continue
            info = connector["info"]
            if not info:
                print(name)
                continue
            parts = [name, info["edid"], info["model"]]
            if info["unique"] != info["model"]:
                parts.append(info["unique"])
            print(" ".join(parts))


    def main():
        parser = argparse.ArgumentParser(prog="display-layout")
        parser.add_argument(
            "command",
            nargs="?",
            default="apply",
            choices=["apply", "watch", "selectors"],
        )
        parser.add_argument(
            "--backend",
            choices=["auto", "xorg", "sway"],
            default="auto",
        )
        parser.add_argument("--watch", action="store_true")
        parser.add_argument("--dry-run", action="store_true")
        args = parser.parse_args()
        if args.watch:
            args.command = "watch"

        if args.command == "selectors":
            print_selectors()
            return

        cfg = load_config()
        backend = resolve_backend(args.backend)
        if args.command == "watch":
            watch(backend, cfg)
        else:
            apply_backend(backend, cfg, args.dry_run)


    if __name__ == "__main__":
        main()
  '';

  displayLayout = pkgs.writeShellApplication {
    name = "display-layout";
    runtimeInputs = [ pkgs.python3 pkgs.systemd pkgs.coreutils ]
      ++ lib.optionals cfg.xorg.enable [ pkgs.xlayoutdisplay pkgs.xrandr pkgs.xrdb ]
      ++ lib.optional cfg.sway.enable pkgs.sway;
    text = ''
      export DISPLAY_LAYOUT_CONFIG=${lib.escapeShellArg "${layoutConfig}"}
      exec ${pkgs.python3}/bin/python3 ${layoutScript} "$@"
    '';
  };
in
{
  options.local.laptop.displayLayout = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to install the display layout helper.";
    };

    xorg.enable = lib.mkOption {
      type = lib.types.bool;
      default = config.services.xserver.windowManager.i3.enable;
      description = "Invoke the display layout helper from the X11/i3 session.";
    };

    sway.enable = lib.mkOption {
      type = lib.types.bool;
      default = config.programs.sway.enable;
      description = "Invoke the display layout helper from the Sway session.";
    };

    command = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${displayLayout}/bin/display-layout";
      description = "Path to the display layout helper.";
    };

    outputs = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          selector = lib.mkOption {
            type = lib.types.str;
            description = "Connector name, edid:<hash>, or model/serial selector.";
          };
          scale = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Optional xrandr-style scale for this output, e.g. 0.75x0.75.";
          };
          maxResolution = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Optional maximum mode for this output in Sway.";
          };
        };
      });
      default = [ ];
      description = "Outputs in left-to-right order; unmatched outputs keep their compositor defaults.";
    };

    primary = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional primary output selector for X11.";
    };

    targetResolution = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Logical target size for outputs in the layout.";
    };

    dpi = lib.mkOption {
      type = lib.types.ints.positive;
      default = 96;
      description = "Xft DPI for the X11 layout.";
    };

    rate = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Optional refresh rate for the layout.";
    };

    maxResolution = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional maximum mode passed to xlayoutdisplay for X11.";
    };

    debounceSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 1;
      description = "Seconds to wait after the last display event before applying the layout.";
    };

    stabilitySamples = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = "Identical DRM samples required before applying the X11 layout.";
    };

    stabilityIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Seconds between DRM samples for the X11 layout.";
    };

    stabilityTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = "Maximum seconds to wait for a stable DRM topology for the X11 layout.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ displayLayout ];
  };
}
