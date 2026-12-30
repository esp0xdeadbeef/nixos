{ inputs
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  # Public keys of the dedicated remote-builder identities for the hosts allowed
  # to offload builds to this builder. Each client generates this with
  # `sudo ssh-keygen -t ed25519 -N "" -f /root/.ssh/id_remote-builder` and
  # records the resulting .pub under ssh-keys/deadbeef/remote-builder/<host>/ via
  # ssh-keys/manifest.json (see profiles.nixos.nix.remote-builder-client).
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  imports = [
    profiles.nixos.boot.lanzaboote
    profiles.nixos.boot.tpm2
    profiles.nixos.laptop.intel-workstation
    profiles.nixos.network.cobalt-wifi-client
    profiles.nixos.network.nebula-mesh
    # No vm-host.nixos-shell / nixos-shell-servers: this host used to run the
    # cobalt site stack (s-router-cobalt, s-nebula-cobalt, both AP VMs) next to
    # the Thunderbolt-docked routers NICs.  The router moved to s-nodus (which
    # terminates the cobalt trunk itself), so those VMs live there now.
    profiles.nixos.llm.ollama-base
    profiles.nixos.llm.open-webui
    profiles.nixos.llm-clients.agents-all
    # Provider profile: declares sops.secrets."deepseek-api" and
    # sops.secrets."xfield-api" (pinned below to the deadbeef-scoped file).
    # agents-all selects packages only and does not declare provider secrets.
    profiles.nixos.llm-clients.claude-deepseek
    profiles.nixos.containers.firefox-vnc
    profiles.nixos.ssh.password-login
    profiles.nixos.users.sudo-nopasswd
    profiles.nixos.nix.remote-builder-client
    profiles.nixos.nix.remote-builder-server
    profiles.nixos.nix.cache-server

    inputs.disko.nixosModules.disko
    inputs.nixos-hardware.nixosModules.common-cpu-intel
    inputs.nixos-hardware.nixosModules.common-gpu-intel
    inputs.nixos-hardware.nixosModules.common-pc-laptop
    inputs.nixos-hardware.nixosModules.common-pc-laptop-ssd

    ./1-custom-packages/burp-fix.nix
    ./hardware/audio-and-bluetooth.nix
    ./hardware/bootloader.nix
    ./hardware/hardware-configuration.nix
    ./hardware/impermanence.nix
    ./hardware/nvidia.nix
    ./hardware/sound-fix.nix
    ./hardware/memory.nix
    ./disko/build_disko.nix
    ./llms/ollama.nix
    ./lxc/bind-to-lxc.nix
  ];

  local.nix.remoteBuilderServer = {
    enable = true;
    # l-envil is an x86_64 laptop and intentionally does not emulate aarch64
    # here; aarch64 offloads stay on the dedicated s-sigma/s-tau builders.
    clients = {
      l-esp.keys = sshKeys.trustedKeysFor "remote-builder/l-esp";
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
    self = "l-envil-builder";
    class = "laptop";
  };

  users.users.deadbeef.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysForAll [ "s-agents" "l-portal" "l-esp" "l-envil" ];
  services.openssh.settings.PermitRootLogin = "prohibit-password";
  users.users.root.openssh.authorizedKeys.keys =
    sshKeys.trustedKeysFor "s-agents";

  # Signed Nix binary cache used by Autopersist sandbox targets over Nebula.
  # The per-client gateway forwards 100.65.1.1:5001 to this host; harmonia
  # serves signed paths from the live l-envil store using the persisted key.
  local.nix.cacheServer = {
    enable = true;
    bindAddress = "100.64.0.13";
    port = 5001;
    secretKeyFile = "/var/lib/autopersist/nix-cache-key.sec";
  };

  # The two provider keys this host runs agents with. Both are the same values
  # l-esp and s-agents use (l-esp reads them from l-esp-default-deadbeef.yaml,
  # s-agents from s-agents.yaml), so the wrappers on all three hosts talk to one
  # DeepSeek/xfield account. The file is deadbeef-scoped rather than the default
  # root-only l-envil-default.yaml so home-manager can read them for the user's
  # agent config (see the home-manager deepseek/claude-code profiles).
  sops.secrets."xfield-api".sopsFile = relativeRepo.sourcePath "secrets/l-envil-default-deadbeef.yaml";

  # No nix.settings.max-jobs / cores override: the daemon runs at Nix's
  # defaults (max-jobs = auto, cores = 0), so one job per hardware thread and
  # each job free to use every core.  This host used to be capped to 2/2
  # because the FRITZ!SFP XGS-PON adapter in the Thunderbolt cage drew enough
  # current to trip the power supply; that adapter is gone.

  local.network.private.enable = false;

  # No boot.kernelPatches here on purpose. Any patch makes this host compile
  # the whole kernel from source instead of substituting it from the binary
  # cache, and the mt7925-force-5ghz patch that used to live here only applied
  # to the Netgear A8000 (0846:9072) USB adapter, which l-envil no longer uses.
  # That patch is still required by s-ap-nighthawk, so it stays in ./patches.

  warnings = [
    "l-envil: systemd-hibernate.service disables systemd's user.slice freezer because hibernate froze immediately after freezing user.slice; remove this once the upstream/systemd sleep-stack issue is fixed."
  ];

  # Use the firmware's ACPI S4 path. The previous shutdown fallback wrote a
  # valid image, but hung before powering off after the BIOS update.
  environment.etc."systemd/sleep.conf.d/10-hibernate-platform-mode.conf".text = ''
    [Sleep]
    HibernateMode=platform
  '';

  systemd.services.systemd-hibernate.environment.SYSTEMD_SLEEP_FREEZE_USER_SESSIONS = "false";

  hardware.intelgpu.vaapiDriver = "intel-media-driver";

  local.laptop.monitorLayouts.samsungLu28r55Desk = {
    enable = true;
    targetResolution = "3840x2160";
    internalScale = "0.75x0.75";
  };

  # l-envil's dGPU is an Ada Lovelace RTX 4070 Laptop GPU (compute
  # capability 8.9). The old [ "8.6" ] (sm_86-only) build silently fell back
  # to CPU. Target 8.9 exactly. cudaForwardCompat adds compute_89 PTX for
  # consumers that honour gencode (hashcat); ollama only uses realArches.
  nixpkgs.config = {
    cudaCapabilities = [ "8.9" ];
    cudaForwardCompat = true;
  };

  users.users.deadbeef.extraGroups = [ "wheel" ];

  # Workaround: nixpkgs man-db manualPages default errors.
  documentation.man.man-db.enable = false;

  environment.systemPackages = [
    pkgs.mxbuild
  ];

  system.stateVersion = "24.11";
}
