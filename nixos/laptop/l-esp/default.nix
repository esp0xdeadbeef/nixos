{ inputs
, lib
, profiles
, relativeRepo
, ...
}:
let
  # Public keys of the dedicated remote-builder identities for the hosts allowed
  # to offload builds to this builder. Each client generates this with
  # `sudo ssh-keygen -t ed25519 -N "" -f /root/.ssh/id_remote-builder` and
  # records the resulting .pub in ssh-keys/manifest.json (see
  # profiles.nixos.nix.remote-builder-client).
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  imports = [
    profiles.nixos.boot.lanzaboote
    profiles.nixos.boot.tpm2
    profiles.nixos.laptop.intel-workstation
    profiles.nixos.gaming.steam
    profiles.nixos.network.cobalt-wifi-client
    profiles.nixos.network.nebula-mesh
    profiles.nixos.virtualization.lxc-container
    profiles.nixos.vm-host.nixos-shell
    profiles.nixos.llm.ollama-base
    profiles.nixos.llm-clients.agents-all
    # Provider profile: declares sops.secrets."deepseek-api" and
    # sops.secrets."xfield-api" (whose sopsFile is pinned to the
    # deadbeef-scoped file below). agents-all selects packages
    # only and does not declare provider secrets.
    profiles.nixos.llm-clients.claude-deepseek
    profiles.nixos.nix.remote-builder-client
    profiles.nixos.nix.remote-builder-server

    inputs.nixos-hardware.nixosModules.lenovo-thinkpad-p16s-intel-gen2

    ./connect-nas
    ./hardware
    ./optional
    ./nixos-shell-servers
  ];

  services.ollama.loadModels = profiles.nixos.llm.model-sets.workstation;

  local.gaming.steam.enable = true;

  local.nix.remoteBuilderServer = {
    enable = true;
    # l-esp is an x86_64 laptop; aarch64 offloads stay on l-portal (native) and
    # the emulating s-sigma/s-tau builders.
    clients = {
      l-envil.keys = sshKeys.trustedKeysFor "remote-builder/l-envil";
      l-portal.keys = sshKeys.trustedKeysFor "remote-builder/l-portal";
      s-gamma.keys = sshKeys.trustedKeysFor "remote-builder/s-gamma";
      s-sigma.keys = sshKeys.trustedKeysFor "remote-builder/s-sigma";
      # s-nodus (BPI-R4 Pro 4E): 4-core aarch64 board with 4 GiB of RAM.  Its
      # large closures -- the QEMU-inclusive one especially -- cannot be built
      # on the board, so it offloads here.  Small config derivations still
      # build locally (nix.settings.max-jobs = 2) so the board can bootstrap
      # when no builder is reachable: the builders are reached over nebula,
      # which needs the secrets, which come from a rebuild.
      s-nodus.keys = sshKeys.trustedKeysFor "remote-builder/s-nodus";
      s-tau.keys = sshKeys.trustedKeysFor "remote-builder/s-tau";
    };
  };

  local.nix.remoteBuilderClient = {
    self = "l-esp-builder";
    class = "laptop";
  };

  # Breakglass: allow the operator keys to log in to root@l-esp directly.
  services.openssh.settings.PermitRootLogin = "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "l-portal" "l-esp" "l-esp-root" "s-agents" ];
  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "s-agents" "l-portal" "l-esp" "l-envil" ];

  # i7-12850HX: 16 cores / 24 threads, also used interactively. Cap the daemon
  # so local and offloaded builds cannot fully throttle the laptop.
  nix.settings = {
    max-jobs = 4;
    cores = 4;
  };

  sops.secrets."xfield-api".sopsFile = relativeRepo.sourcePath "secrets/l-esp-default-deadbeef.yaml";

  # l-esp-default.yaml is root-only; the cobalt lighthouse public IP is
  # kept in the deadbeef-scoped file instead.
  sops.secrets."nebula-cobalt-lighthouse-public-ip".sopsFile = relativeRepo.sourcePath "secrets/l-esp-default-deadbeef.yaml";

  hardware.nvidia.prime = {
    intelBusId = "PCI:00:02:0";
    nvidiaBusId = "PCI:01:00:0";
  };

  services.autorandr.enable = lib.mkForce false;
  local.laptop.autorandrDefault.enable = false;

  # Lanzaboote/Secure Boot is shared with l-envil, s-tau and s-sigma. Only the
  # per-machine facts are stated here; the PKI bundle takes the profile default
  # (/persist/var/lib/sbctl). Verified on l-envil that /persist/var/lib/sbctl is
  # the only bundle that exists -- /etc/secureboot and /persist/etc/secureboot
  # are legacy spellings that nothing creates on the laptops.
  local.boot.lanzaboote = {
    enable = true;
    autoGenerateKeys = true;
  };

  local.laptop.monitorLayouts.samsungLu28r55Desk = {
    enable = true;
    targetResolution = "3840x2160";
    internalScale = "1x1";
  };

  environment.etc.hosts.enable = false;

  # Workaround: nixpkgs man-db manualPages default errors.
  documentation.man.man-db.enable = false;

  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ATTR{idVendor}=="0e8d", MODE="0660", GROUP="users", TAG+="uaccess"
    SUBSYSTEM=="usb", ATTR{idVendor}=="22d9", ATTR{idProduct}=="0006", MODE="0660", GROUP="users", TAG+="uaccess"
    SUBSYSTEM=="tty", KERNEL=="ttyACM[0-9]*", ATTRS{idVendor}=="22d9", ATTRS{idProduct}=="0006", MODE="0660", GROUP="users", TAG+="uaccess"
  '';

  systemd.tmpfiles.rules = [
    "d /home/deadbeef/.quickget/windows-10 0755 deadbeef users -"
    "h /home/deadbeef/.quickget/windows-10 - - - - +C"
    "d /home/deadbeef/.quickget/windows-11 0755 deadbeef users -"
    "h /home/deadbeef/.quickget/windows-11 - - - - +C"
  ];

  system.stateVersion = "24.11";
}
