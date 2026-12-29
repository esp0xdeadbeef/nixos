{ inputs
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  hostName = builtins.baseNameOf (builtins.dirOf __curPos.file);
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  imports = [
    profiles.nixos.base.default
    profiles.nixos.laptop.default
    profiles.nixos.network.cobalt-wifi-client
    profiles.nixos.network.nebula-mesh
    profiles.nixos.boot.usb-removable
    profiles.nixos.workstation.packet-capture
    profiles.nixos.desktop.i3
    profiles.nixos.editors.neovim
    profiles.nixos.hardware.clock-sync
    profiles.nixos.hardware.memory
    profiles.nixos.home-manager.deadbeef
    profiles.nixos.nix.flake-inputs
    profiles.nixos.nixpkgs.local-overlays
    profiles.nixos.sops.persist-root-ssh
    profiles.nixos.ssh.password-login
    profiles.nixos.users.deadbeef-sops
    profiles.nixos.users.sudo-nopasswd
    profiles.nixos.nix.remote-builder-client
    profiles.nixos.nix.remote-builder-server

    inputs.disko.nixosModules.disko
    inputs.sops-nix.nixosModules.sops

    ./hardware/bootloader.nix
    ./hardware/hardware-configuration.nix
    ./hardware/impermanence.nix
    ./hardware/memory.nix
    ./hardware/tpm.nix
    ./disko.nix
    ./packages/packages.nix
    ./packages/widevine.nix

    inputs.nixos-hardware.nixosModules.lenovo-thinkpad-x13s

    profiles.nixos.impermanence.module

    (relativeRepo.module "profiles/nixos/desktop/fonts.nix")

    #(relativeRepo.module "profiles/nixos/desktop/shell-env.nix")
  ];

  sops.defaultSopsFile = relativeRepo.sourcePath "secrets/${hostName}-default.yaml";
  sops.secrets."l-portal-mac" = {
    sopsFile = relativeRepo.sourcePath "secrets/l-portal-mac.yaml";
    key = "mac";
    path = "/run/secrets/l-portal-mac";
  };

  time.timeZone = "Europe/Amsterdam";

  local.workstation.packetCapture.enable = true;

  nixpkgs = {
    overlays = [
      # Widevine patch.
      inputs.nixos-aarch64-widevine.overlays.default
    ];

    hostPlatform = "aarch64-linux";
  };

  networking.hostName = hostName;

  # Automatic upgrades and fleet-prebuild use l-portal-cross-x86_64 instead of
  # the native aarch64 graph. Its derivations are x86_64-linux, so the x86_64
  # builders compile them natively and fleet-prebuild does not emulate native
  # l-portal under qemu-aarch64 on s-sigma. The built system is still aarch64;
  # manual native rebuilds remain available through the l-portal attribute.
  local.nix.autoUpgrade.crossBuild = true;

  local.nix.remoteBuilderServer = {
    enable = true;
    # l-portal is the fleet's native aarch64 builder (ThinkPad X13s, Snapdragon
    # 8cx Gen 3). No binfmt: it serves aarch64 directly. It is the weakest host
    # (8 cores, 14 GiB, passively cooled), so it is capped to ~2 build cores.
    clients = {
      l-envil.keys = sshKeys.trustedKeysFor "remote-builder/l-envil";
      l-esp.keys = sshKeys.trustedKeysFor "remote-builder/l-esp";
      s-gamma.keys = sshKeys.trustedKeysFor "remote-builder/s-gamma";
      s-sigma.keys = sshKeys.trustedKeysFor "remote-builder/s-sigma";
      # s-nodus (BPI-R4 Pro 4E): 4-core aarch64 board with 4 GiB of RAM.  Its
      # large closures cannot be built on the board, so it offloads here -- and
      # l-portal is the native aarch64 builder, so this is the one s-nodus most
      # wants to reach.  Small config derivations still build locally
      # (nix.settings.max-jobs = 2) so the board can bootstrap when no builder
      # is reachable.
      s-nodus.keys = sshKeys.trustedKeysFor "remote-builder/s-nodus";
      s-tau.keys = sshKeys.trustedKeysFor "remote-builder/s-tau";
    };
  };

  local.nix.remoteBuilderClient = {
    self = "l-portal-builder";
    class = "laptop";
  };

  # Limit the daemon to ~2 build cores: at most 2 concurrent single-core jobs
  # for local and offloaded builds alike, leaving the rest of the SoC free for
  # the portal's own duties.
  nix.settings = {
    max-jobs = 2;
    cores = 1;
  };
  networking.networkmanager.enable = true;
  services.udev.extraRules =
    let
      lPortalMacScript = pkgs.writeShellScript "l-portal-set-mac" ''
        exec ${pkgs.iproute2}/bin/ip link set dev "$1" address "$(cat /run/secrets/l-portal-mac)"
      '';
    in
    ''
      ACTION=="add", SUBSYSTEM=="net", KERNELS=="0006:01:00.0", RUN+="${lPortalMacScript} $name"
    '';

  # The NIC is probed before sops-install-secrets runs, so re-trigger the udev
  # rule once the SOPS MAC secret is available.
  systemd.services.l-portal-mac-udev = {
    description = "Apply the SOPS-backed l-portal NIC MAC after secrets are ready";
    wantedBy = [ "multi-user.target" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.systemd}/bin/udevadm trigger --subsystem-match=net --attr-match=KERNELS=0006:01:00.0
    '';
  };
  warnings = [
    "l-portal: systemctl hibernate is intentionally blocked because X13s cold hibernate restore currently crashes after image restore; use documented debug sysfs tests only."
  ];
  services.autorandr.enable = lib.mkForce false;
  systemd.services.systemd-hibernate = {
    serviceConfig.ExecStart = lib.mkForce [
      ""
      (pkgs.writeShellScript "l-portal-block-hibernate" ''
        printf '%s\n' \
          "ERROR: hibernate is disabled on l-portal." \
          "Reason: X13s cold hibernate restore currently crashes after the image is restored." \
          "See: nixos/laptop/l-portal/hibernate-analyse.md" >&2
        exit 1
      '')
    ];
  };
  # 4k blackscreens l-portal's external outputs because the framebuffer is too small.
  local.laptop.monitorLayouts.samsungLu28r55Desk = {
    enable = true;
    externalMaxResolution = "2560x1440";
  };
  security.rtkit.enable = true;
  hardware.enableRedistributableFirmware = true;

  specialisation = {
    debug.configuration = {
      system.autoUpgrade.enable = lib.mkForce false;
      boot.kernelParams = lib.mkBefore [
        "no_console_suspend"
        "ignore_loglevel"
        "printk.time=1"
        "log_buf_len=16M"
        "initcall_debug"
        "pm_debug_messages"
        "drm.debug=0x1e"
      ];
      # The X13s currently reports a storm of false pmic_resin power-key events
      # immediately after hibernate resume. If logind handles those, it powers
      # off the machine before we can diagnose the resumed session.
      services.logind.settings.Login = {
        HandlePowerKey = "ignore";
        HandlePowerKeyLongPress = "ignore";
      };
      # Debug-only hibernate isolation blacklists. Keep the base mhi module
      # available for ath11k_pci; only disable WWAN-facing drivers here.
      boot.blacklistedKernelModules = [
        "mhi_pci_generic"
        "mhi_wwan_ctrl"
        "mhi_wwan_mbim"
        "qcom_camss"
        "qcom_spmi_adc_tm5"
        "qcom_spmi_temp_alarm"
        "qcom_spmi_adc5"
      ];
      boot.kernel.sysctl = {
        "kernel.softlockup_panic" = 1;
        "kernel.panic" = 10;
      };
      systemd.services.systemd-hibernate.environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "false";
    };
    manual-unlock.configuration = {
      local.boot.clevisTangUnlock.enable = lib.mkForce false;
    };
  };

  users.mutableUsers = false;

  users.users.deadbeef = {
    openssh.authorizedKeys.keys =
      sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "l-esp-alt" "l-esp-root" "s-agents" ];

    extraGroups = [
      "wheel"
    ];
  };

  system.stateVersion = "24.11";
}
