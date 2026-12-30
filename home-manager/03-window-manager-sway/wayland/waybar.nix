{ config
, lib
, pkgs
, ...
}:

let
  # Same palette/font/icon language as the i3status-rust solarized-dark config,
  # ported to Waybar so the sway bar has working appindicator/DBusMenu trays.
  ipStatus = pkgs.writeShellScriptBin "waybar-ip" ''
    set -eu
    state="''${XDG_RUNTIME_DIR:-/tmp}/waybar-ip-index"
    entries=()
    ipv4=$(${pkgs.iproute2}/bin/ip -4 -o address show up scope global \
      | ${pkgs.gawk}/bin/awk '$2 ~ /^wl/ {split($4, a, "/"); print a[1]; exit}')
    ipv6=$(${pkgs.iproute2}/bin/ip -6 -o address show up scope global \
      | ${pkgs.gawk}/bin/awk '$2 ~ /^wl/ {split($4, a, "/"); print a[1]; exit}')
    public4=$(${pkgs.curl}/bin/curl -fsS --max-time 3 https://ifconfig.me -4 2>/dev/null \
      || ${pkgs.curl}/bin/curl -fsS --max-time 3 https://ifconfig.co -4 2>/dev/null || true)
    public6=$(${pkgs.curl}/bin/curl -fsS --max-time 3 https://ifconfig.me -6 2>/dev/null \
      || ${pkgs.curl}/bin/curl -fsS --max-time 3 https://ifconfig.co -6 2>/dev/null || true)
    public4=$(${pkgs.coreutils}/bin/tr -d '[:space:]' <<< "$public4")
    public6=$(${pkgs.coreutils}/bin/tr -d '[:space:]' <<< "$public6")
    if [ -n "$ipv4" ]; then entries+=("🏠 $ipv4"); fi
    if [ -n "$ipv6" ]; then entries+=("🏠 $ipv6"); fi
    if [ -n "$public4" ]; then entries+=("🌍 $public4"); fi
    if [ -n "$public6" ]; then entries+=("🌍 $public6"); fi
    count=''${#entries[@]}
    if [ "$count" -eq 0 ]; then
      exit 0
    fi
    idx=0
    if [ -r "$state" ]; then
      idx=$(${pkgs.coreutils}/bin/cat "$state" 2>/dev/null || echo 0)
    fi
    idx=$(${pkgs.coreutils}/bin/tr -cd '0-9' <<< "$idx")
    if [ -z "$idx" ]; then idx=0; fi
    if [ "$#" -gt 0 ] && [ "$1" = "--next" ]; then
      idx=$(( (idx + 1) % count ))
      printf '%s\n' "$idx" > "$state"
    else
      idx=$(( idx % count ))
    fi
    printf '%s\n' "''${entries[$idx]}"
  '';

  diskCycle = pkgs.writeShellScriptBin "waybar-disk-cycle" ''
    set -eu
    idx=$(( ($(${pkgs.coreutils}/bin/date +%s) / 20) % 2 ))
    if [ "$idx" -eq 0 ] || [ ! -d /mnt/second-ssd ]; then
      ${pkgs.coreutils}/bin/df -h / | ${pkgs.gawk}/bin/awk 'NR==2 {print "/: "$4}'
    else
      ${pkgs.coreutils}/bin/df -h /mnt/second-ssd | ${pkgs.gawk}/bin/awk 'NR==2 {print "mnt: "$4}'
    fi
  '';

  gpuLoad = pkgs.writeShellScriptBin "waybar-gpu-load" ''
    set -eu
    if command -v nvidia-smi >/dev/null 2>&1; then
      load=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits | head -1)
    elif command -v rocm-smi >/dev/null 2>&1; then
      load=$(rocm-smi --showuse | ${pkgs.gawk}/bin/awk '/GPU use/ {gsub("%", "", $NF); print $NF; exit}')
    else
      exit 0
    fi
    printf '%s%%\n' "$load"
  '';

  batteryIcons = [
    "󰁺" # 10
    "󰁻" # 20
    "󰁼" # 30
    "󰁽" # 40
    "󰁾" # 50
    "󰁿" # 60
    "󰂀" # 70
    "󰂁" # 80
    "󰂂" # 90
    "󰁹" # 100
  ];

  netIcons = [
    "󰤯"
    "󰤟"
    "󰤢"
    "󰤥"
    "󰤨"
  ];

  rightModules =
    [
      "network"
      "custom/ip"
      "pulseaudio"
      "custom/disk"
      "memory"
      "cpu"
      "custom/gpu"
    ]
    ++ lib.optional config.local.i3.statusRust.battery.enable "battery"
    ++ [
      "clock"
      "tray"
    ];

  waybarConfig = {
    layer = "top";
    position = "bottom";
    height = 26;
    spacing = 0;
    "modules-left" = [
      "sway/workspaces"
      "sway/mode"
    ];
    "modules-center" = [ ];
    "modules-right" = rightModules;

    "sway/workspaces" = {
      format = "{name}";
      "disable-scroll" = false;
    };

    "sway/mode" = {
      format = " {}";
    };

    network = {
      interval = 60;
      format-wifi = " {icon} {signalStrength}% {essid} {frequency}GHz via {ifname} ";
      format-ethernet = " {icon} LAN via {ifname} ";
      format-linked = " {icon} linked via {ifname} ";
      format-disconnected = " {icon} disconnected ";
      format-disabled = " {icon} disabled ";
      "format-icons" = netIcons;
      "on-click" = "${pkgs.networkmanagerapplet}/bin/nm-connection-editor";
      "on-click-right" = "${pkgs.networkmanagerapplet}/bin/nm-connection-editor";
    };

    "custom/ip" = {
      exec = "${ipStatus}/bin/waybar-ip";
      format = " {text} ";
      interval = 60;
      "exec-on-event" = true;
      "on-click" = "${ipStatus}/bin/waybar-ip --next";
      "hide-empty-text" = true;
    };

    pulseaudio = {
      format = " {icon} {volume}% ";
      "format-muted" = "  muted ";
      "format-bluetooth" = " {icon} {volume}% ";
      "format-icons" = {
        default = [
          ""
          ""
          ""
        ];
      };
      "scroll-step" = 5;
      "on-click" = "${pkgs.pavucontrol}/bin/pavucontrol";
      "on-click-right" = "${pkgs.pavucontrol}/bin/pavucontrol";
    };

    "custom/disk" = {
      exec = "${diskCycle}/bin/waybar-disk-cycle";
      format = " {text} ";
      interval = 20;
    };

    memory = {
      interval = 30;
      format = "  {percentage}% ";
    };

    cpu = {
      interval = 5;
      format = "  {usage}% ";
    };

    "custom/gpu" = {
      exec = "${gpuLoad}/bin/waybar-gpu-load";
      format = " 󰢮 {text} ";
      interval = 1;
      "hide-empty-text" = true;
    };

    battery = {
      interval = 30;
      format = " {icon} {capacity}% {time} ";
      "format-time" = "{H}h {M}m";
      "format-icons" = batteryIcons;
      "tooltip-format" = "Battery {capacity}% {timeTo}";
    };

    clock = {
      interval = 1;
      format = " {:%Y-%m-%d %H:%M:%S} ";
    };

    tray = {
      "icon-size" = 16;
      spacing = 4;
    };
  };

  style = ''
    * {
      font-family: "JetBrainsMono Nerd Font Mono", "DejaVu Sans Mono", "Font Awesome 6 Free Solid", "Font Awesome 6 Free", "Font Awesome 6 Brands", "Noto Color Emoji";
      font-size: 11pt;
      border: none;
      min-height: 0;
    }

    window#waybar {
      background: rgba(40, 42, 54, 0.44);
      color: #f8f8f2;
    }

    #workspaces {
      margin: 0;
      padding: 0;
    }

    #workspaces button {
      padding: 0 2px;
      min-width: 22px;
      color: #f8f8f2;
      background: rgba(40, 42, 54, 0.44);
      border: 2px solid rgba(40, 42, 54, 0.44);
      border-radius: 0;
      box-shadow: none;
    }

    #workspaces button.focused {
      color: #282a36;
      background: #50fa7b;
      border-color: rgba(80, 250, 123, 0.44);
    }

    #workspaces button.visible {
      color: #282a36;
      background: #8be9fd;
      border-color: rgba(139, 233, 253, 0.44);
    }

    #workspaces button.urgent {
      color: #282a36;
      background: rgba(255, 85, 85, 0.44);
      border-color: rgba(47, 52, 58, 0.44);
    }

    #mode {
      background: rgba(47, 52, 58, 0.44);
      color: #f8f8f2;
    }

    .modules-right > widget > label,
    .modules-right > widget > box > label,
    #tray {
      padding: 0 4px;
    }

    #custom-gpu.empty {
      min-width: 0;
      padding: 0;
    }
  '';
in
{
  home.packages = [ pkgs.waybar ];

  home.file.".config/waybar/config".text = builtins.toJSON waybarConfig;
  home.file.".config/waybar/style.css".text = style;
}
