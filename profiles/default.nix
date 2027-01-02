{
  mail = {
    inventory = import ./mail/inventory.nix;
    mailbox-sets = import ./mail/mailbox-sets.nix;
  };

  nixos = {
    base = {
      default = import ./nixos/base;
      common = import ./nixos/base/common.nix;
      maintenance = import ./nixos/base/maintenance.nix;
      system = import ./nixos/base/system.nix;
    };
    core = import ./nixos/core;
    boot = {
      clevis-tang-unlock = import ./nixos/boot/clevis-tang-unlock.nix;
      lanzaboote = import ./nixos/boot/lanzaboote.nix;
      secure-boot-tools = import ./nixos/boot/secure-boot-tools.nix;
      tpm2 = import ./nixos/boot/tpm2.nix;
      usb-removable = import ./nixos/boot/usb-removable.nix;
    };
    desktop = {
      common = import ./nixos/desktop/common.nix;
      gnome = import ./nixos/desktop/gnome.nix;
      i3 = import ./nixos/desktop/i3.nix;
      keyring = import ./nixos/desktop/keyring.nix;
      sway = import ./nixos/desktop/sway.nix;
    };
    gaming = {
      steam = import ./nixos/gaming/steam.nix;
    };
    backup = {
      nas-mirror = import ./nixos/backup/nas-mirror.nix;
      offsite-push = import ./nixos/backup/offsite-push.nix;
      offsite-target = import ./nixos/backup/offsite-target.nix;
    };
    containers = {
      etcd = import ./nixos/containers/etcd.nix;
      firefox-vnc = import ./nixos/containers/firefox-vnc.nix;
      k3s = import ./nixos/containers/k3s.nix;
      k3s-clusters = import ./nixos/containers/k3s-clusters.nix;
      k3s-guest = import ./nixos/containers/k3s-guest.nix;
      lxd-node = import ./nixos/containers/lxd-node.nix;
      k3s-contexts = import ./nixos/containers/k3s-contexts.nix;
      k3s-supply = import ./nixos/containers/k3s-supply.nix;
      k3s-supply-layer = import ./nixos/containers/k3s-supply-layer.nix;
      nixos-container = import ./nixos/containers/nixos-container;
    };
    editors = {
      neovim = import ./nixos/editors/neovim;
    };
    packages = {
      workstation = import ./nixos/packages/workstation.nix;
    };
    nixpkgs = {
      allow-unfree = import ./nixos/nixpkgs/allow-unfree.nix;
      alternate-tree = import ./nixos/nixpkgs/alternate-tree.nix;
      local-overlays = import ./nixos/nixpkgs/local-overlays.nix;
    };
    nix = {
      binary-cache = import ./nixos/nix/binary-cache.nix;
      cache-server = import ./nixos/nix/cache-server.nix;
      flake-inputs = import ./nixos/nix/flake-inputs.nix;
      prebuild-authority = import ./nixos/nix/prebuild-authority.nix;
      remote-builder-server = import ./nixos/nix/remote-builder-server.nix;
      remote-builder-client = import ./nixos/nix/remote-builder-client.nix;
    };
    shell = {
      fish = import ./nixos/shell/fish.nix;
      zsh-prompt = import ./nixos/shell/zsh-prompt.nix;
    };
    topology = {
      default = import ./nixos/topology;
    };
    home-manager = {
      deadbeef = import ./nixos/home-manager/deadbeef.nix;
    };
    hardware = {
      clock-sync = import ./nixos/hardware/clock-sync.nix;
      memory = import ./nixos/hardware/memory.nix;
    };
    ssh = {
      authorized-keys-cleanup = import ./nixos/ssh/authorized-keys-cleanup.nix;
      deadbeef-authorized-keys = import ./nixos/ssh/deadbeef-authorized-keys.nix;
      s-agents-authorized-keys = import ./nixos/ssh/s-agents-authorized-keys.nix;
      password-login = import ./nixos/ssh/password-login.nix;
    };
    network = {
      cobalt-wifi-client = import ./nixos/network/cobalt-wifi-client.nix;
      nebula-lighthouse = import ./nixos/network/nebula-lighthouse.nix;
      nebula-mesh = import ./nixos/network/nebula-mesh.nix;
      nebula-mesh-lighthouse = import ./nixos/network/nebula-mesh-lighthouse.nix;
      nebula-clusters = import ./nixos/network/nebula-clusters.nix;
      nebula-cluster = import ./nixos/network/nebula-cluster.nix;
      edge-ingress = import ./nixos/network/edge-ingress.nix;
      edge-dns = import ./nixos/network/edge-dns.nix;
      edge-deploy-target = import ./nixos/network/edge-deploy-target.nix;
      private = import ./nixos/network/private.nix;
      router-vlan2-runtime-contract = import ./nixos/network/router-vlan2-runtime-contract.nix;
      workstation = import ./nixos/network/workstation.nix;
    };
    mail = {
      classifier = import ./nixos/mail/classifier;
      lane = import ./nixos/mail/lane.nix;
      mailbox-sets = import ./nixos/mail/mailbox-sets.nix;
      server = import ./nixos/mail/server;
      status-digest = import ./nixos/mail/status-digest.nix;
      status-report = import ./nixos/mail/status-report.nix;
    };
    web = {
      portal = import ./nixos/web/portal.nix;
      redirect-domains = import ./nixos/web/redirect-domains.nix;
      server = import ./nixos/web/server;
      tax-share = import ./nixos/web/tax-share.nix;
    };
    server = {
      dell = import ./nixos/server/dell.nix;
      dell-vm-host = import ./nixos/server/dell-vm-host.nix;
      no-sleep = import ./nixos/server/no-sleep.nix;
      weekly-auto-upgrade = import ./nixos/server/weekly-auto-upgrade.nix;
    };
    sops = {
      persist-root-ssh = import ./nixos/sops/persist-root-ssh.nix;
    };
    users = {
      deadbeef-ssh = import ./nixos/users/deadbeef-ssh.nix;
      deadbeef-sops = import ./nixos/users/deadbeef-sops.nix;
      sudo-nopasswd = import ./nixos/users/sudo-nopasswd.nix;
    };
    virtualization = {
      docker = import ./nixos/virtualization/docker.nix;
      host = import ./nixos/virtualization/host.nix;
      libvirt = import ./nixos/virtualization/libvirt.nix;
      lxc = import ./nixos/virtualization/lxc.nix;
      lxc-container = import ./nixos/virtualization/lxc-container.nix;
      pci-passthrough = import ./nixos/virtualization/pci-passthrough.nix;
      pci-passthrough-guest = import ./nixos/virtualization/pci-passthrough-guest.nix;
      podman = import ./nixos/virtualization/podman.nix;
    };
    llm-clients = {
      cache = import ./nixos/llm-clients/cache.nix;
      agents = import ./nixos/llm-clients/agents.nix;
      agents-all = import ./nixos/llm-clients/agents-all.nix;
      claude-deepseek = import ./nixos/llm-clients/claude-deepseek.nix;
      agent-model = import ./nixos/llm-clients/agent-model.nix;
    };
    llm = {
      model-sets = import ./nixos/llm/model-sets.nix;
      ollama-base = import ./nixos/llm/ollama-base.nix;
      ollama-gpu-ready = import ./nixos/llm/ollama-gpu-ready.nix;
      ollama-smoke-test = import ./nixos/llm/ollama-smoke-test.nix;
      open-webui = import ./nixos/llm/open-webui.nix;
    };
    impermanence = {
      module = { config, lib, pkgs, relativeRepo, ... }:
        let
          persistPath = "/persist";
          persistConfigs = config.environment.persistence or { };
          usesPersist =
            builtins.hasAttr persistPath persistConfigs
            && (persistConfigs.${persistPath}.enable or true);
        in
        {
          imports = [
            (relativeRepo.module "profiles/nixos/impermanence/nixos.nix")
          ];

          config = lib.mkIf usesPersist {
            environment.systemPackages = with pkgs; [
              age
              ssh-to-age
            ];
          };
        };
      default = import ./nixos/impermanence;
      minimal = import ./nixos/impermanence/minimal.nix;
    };
    laptop = {
      autorandr-default = import ./nixos/laptop/autorandr-default.nix;
      default = import ./nixos/laptop;
      dock = import ./nixos/laptop/dock.nix;
      intel-workstation = import ./nixos/laptop/intel-workstation.nix;
      display-layout = import ./nixos/laptop/display-layout.nix;
      monitor-layouts = import ./nixos/laptop/monitor-layouts.nix;
      power = import ./nixos/laptop/power.nix;
    };
    vm-host = {
      nixos-shell = import ./nixos/vm-host/nixos-shell;
    };
    testing-lane = import ./nixos/testing-lane.nix;
    nixos-shell-host = {
      autologin = import ./nixos/nixos-shell-host/autologin.nix;
      common = import ./nixos/nixos-shell-host/common.nix;
      ssh-nopasswd = import ./nixos/nixos-shell-host/ssh-nopasswd.nix;
    };
    workstation = {
      android = import ./nixos/workstation/android.nix;
      android-emulator = import ./nixos/workstation/android-emulator.nix;
      binary-exploitation = import ./nixos/workstation/binary-exploitation.nix;
      full = import ./nixos/workstation/full.nix;
      packet-capture = import ./nixos/workstation/packet-capture.nix;
      password-cracking = import ./nixos/workstation/password-cracking.nix;
      pentest-cleanup = import ./nixos/workstation/pentest-cleanup.nix;
      pentesting = import ./nixos/workstation/pentesting.nix;
    };
  };

  home-manager = {
    mail = {
      aerc = import ./home-manager/mail/aerc.nix;
      geary = import ./home-manager/mail/geary.nix;
    };
    desktop = {
      window-manager = import ./home-manager/desktop/window-manager.nix;
      i3 = import ./home-manager/desktop-i3/base.nix;
      legcord = import ./home-manager/desktop/legcord.nix;
      thunderbird = import ./home-manager/desktop/thunderbird.nix;
    };
    desktop-i3 = import ./home-manager/desktop-i3;
    desktop-sway = import ./home-manager/desktop-sway;
    lxc-container = import ./home-manager/lxc-container;
    agents-all = import ./home-manager/agents-all.nix;
    claude-code = import ./home-manager/claude-code.nix;
    deepseek = import ./home-manager/deepseek.nix;
    pi = import ./home-manager/pi.nix;
    piModels = import ./home-manager/pi-models.nix;
    sops-install = import ./home-manager/sops-install.nix;
  };
}
