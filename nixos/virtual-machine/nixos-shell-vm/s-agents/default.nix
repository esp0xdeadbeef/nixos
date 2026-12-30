{ config
, inputs
, lib
, relativeRepo
, pkgs
, profiles
, ...
}:

# P0 autonomous worker and fleet break-glass box. Role, declarative access,
# SOPS identity, recovery and the future rename checklist are documented in
# docs/p0xx-breakglass.md.
let
  cacheIdentities = import (relativeRepo.sourceModule "library/binary-cache-identities.nix");
in
{
  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    ./router-bot.nix
    ./agent-chat.nix
    ./agent-queue.nix
    ./cleanup-verifier.nix
    ./repo-watch.nix
    ./secret-alert.nix
    profiles.nixos.mail.lane
    profiles.nixos.nix.binary-cache
    profiles.nixos.llm-clients.agents
    profiles.nixos.llm-clients.claude-deepseek
    profiles.nixos.llm-clients.agent-model
    profiles.nixos.impermanence.default

    # Join the nebula overlay (100.64.0.19). The mesh secrets -- the shared CA
    # and lighthouse endpoints plus this host's own cert (signed by the
    # mesh-ca on s-nebula) -- live in secrets/s-agents.yaml, which is already
    # this host's sops.defaultSopsFile, so the profile's sops.secrets
    # declarations pick it up without a per-key sopsFile override.
    profiles.nixos.network.nebula-mesh
  ];

  # The fleet cache is a binary cache for store paths and derivations, not an
  # eval cache. `nix eval` still runs locally; `nix build`/`nix path-info`
  # can substitute from s-sigma instead of rebuilding.
  local.nix.binaryCache = {
    enable = true;
    url = cacheIdentities.caches.fleet.url;
    publicKeys = [ cacheIdentities.caches.fleet.publicKey ];
  };

  # The VM manager boots the kernel/initrd directly from the host store; a
  # bootloader is neither needed nor installable inside this guest.
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce false;

  sops.defaultSopsFile = relativeRepo.sourcePath "secrets/s-agents.yaml";
  sops.age.sshKeyPaths = [ "/persist/root/.ssh/id_ed25519" ];

  sops.secrets = {
    gh-token = {
      owner = "deadbeef";
      group = "users";
      mode = "0600";
      path = "/run/secrets/gh-token";
    };

    hetzner-token = {
      owner = "deadbeef";
      group = "users";
      mode = "0600";
      path = "/run/secrets/hetzner-token";
    };

    agent-git-endpoint = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/agent-git-endpoint";
      sopsFile = relativeRepo.sourcePath "secrets/agent-git.yaml";
      key = "endpoint";
    };

    agent-git-psk = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/agent-git-psk";
      sopsFile = relativeRepo.sourcePath "secrets/agent-git.yaml";
      key = "psk";
    };

    agent-git-previous-psk = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/agent-git-previous-psk";
      sopsFile = relativeRepo.sourcePath "secrets/agent-git.yaml";
      key = "previous_psk";
    };
  };

  #services.getty.autologinUser =  "deadbeef";
  #services.displayManager.autoLogin.enable = lib.mkForce false;

  services.openssh.settings = {
    PermitRootLogin = "no";
    PasswordAuthentication = true;
    KbdInteractiveAuthentication = true;
  };

  users.users.root.openssh.authorizedKeys.keys = lib.mkForce [ ];
  # The login shell is intentionally left unset so the account inherits
  # users.defaultUserShell, which profiles/nixos/desktop/shell-env.nix pins to
  # zsh. profiles/nixos/shell/zsh-prompt.nix (via the nixos-shell-host common
  # profile) owns the interactive zsh config and oh-my-zsh. Setting
  # users.users.deadbeef.shell here would shadow both with a second opinion.

  # This host is zsh-only; fish is not installed or enabled. Stated explicitly
  # so a future profile import cannot quietly bring it back.
  programs.fish.enable = false;

  # Issue-mail analysis, 24h queued-issue aging and declarative infra checks.
  # All mailbox domains/addresses come from the SOPS env files declared in
  # secret-alert.nix; no concrete address is stored in Nix.
  local.mail.lane = {
    enable = true;
    infraChecks = [
      {
        id = "p0-queue-paused";
        kind = "file_absent";
        path = "/run/agent-queue/PAUSE";
      }
      {
        id = "failed-systemd-units";
        kind = "command_output_empty";
        command = [ "systemctl" "--failed" "--no-legend" "--plain" ];
        timeout = 30;
      }
      {
        id = "agent-queue-service";
        kind = "command_exit_zero";
        command = [ "systemctl" "is-active" "agent-queue" ];
        timeout = 10;
      }
      {
        id = "queue-endpoint";
        kind = "command_exit_zero";
        command = [
          "${pkgs.python3}/bin/python3"
          "${./agent-queue.py}"
          "--check-endpoint"
          "--timeout"
          "5"
        ];
        timeout = 20;
      }
      {
        id = "cleanup-verifier-last";
        kind = "jsonl_last_field";
        path = "/persist/agent-queue/p0-cleanup-verifier.jsonl";
        field = "status";
        expected = "pass";
        missing_ok = true;
      }
      {
        id = "repo-watch-errors";
        kind = "json_field_equals";
        path = "/persist/agent-queue/repo-sync-state.json";
        field = "errors";
        expected = 0;
        missing_ok = true;
      }
      {
        id = "vm-fleet-s-sigma";
        kind = "command_output_empty";
        command = [
          "ssh"
          "-o"
          "BatchMode=yes"
          "-o"
          "ConnectTimeout=10"
          "deadbeef@s-sigma"
          "sudo"
          "-n"
          "/run/current-system/sw/bin/nixos-shell-vm-fleet-check"
        ];
        timeout = 120;
      }
      {
        id = "vm-fleet-s-tau";
        kind = "command_output_empty";
        command = [
          "ssh"
          "-o"
          "BatchMode=yes"
          "-o"
          "ConnectTimeout=10"
          "deadbeef@s-tau"
          "sudo"
          "-n"
          "/run/current-system/sw/bin/nixos-shell-vm-fleet-check"
        ];
        timeout = 120;
      }
    ];
  };

  local.llmClients.agents.packageNames = [
    "claude-code"
    "claw-code"
    "codex"
    "crush"
    "forgecode"
    "gitagent"
    "hermes-agent"
    "hermes-desktop"
    "hermes-hud"
    "mimo-code"
    "nanocoder"
    "oh-my-codex"
    "omp"
    "openclaw"
    "opencode"
    "pi"
    "picoclaw"
    "qwen-code"
    "reasonix"
    "vessel-browser"
    "zeroclaw"
  ];

  security.sudo.extraRules = [
    {
      groups = [ "wheel" ];
      commands = [
        {
          command = "ALL";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];

  # The isolated Ludus libvirt network on s-sigma (virbr0) is reached over the
  # LAN gateway address of s-sigma. Only s-agents is explicitly allowed through
  # s-sigma's libvirt FORWARD rules; this route does not grant host SSH access.
  systemd.services.ludus-lab-route = {
    description = "Route the isolated Ludus lab network via s-sigma";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.iproute2}/bin/ip route replace 192.168.122.0/24 via 192.168.1.98
      ${pkgs.iproute2}/bin/ip route replace 10.1.0.0/16 via 192.168.1.98
      ${pkgs.iproute2}/bin/ip route replace 10.2.0.0/16 via 192.168.1.98
    '';
  };

  environment.systemPackages = with pkgs; [
    btop
    conntrack-tools
    deadnix
    ethtool
    fd
    file
    gcc
    gdb
    gh
    gnumake
    google-chrome
    gron
    htop
    iproute2
    iptables
    iputils
    moreutils
    netcat-openbsd
    nil
    nixpkgs-fmt
    nodejs
    pciutils
    pkg-config
    python3
    ruff
    shellcheck
    socat
    statix
    tmuxp
    tree
    unzip
    usbutils
    zip
  ];

  environment.interactiveShellInit = ''
    if [ -r /run/secrets/gh-token ]; then
      export GH_TOKEN="$(cat /run/secrets/gh-token)"
      export GITHUB_TOKEN="$GH_TOKEN"

      git config --global credential.https://github.com.helper '!gh auth git-credential' >/dev/null 2>&1 || true
      git config --global credential.https://gist.github.com.helper '!gh auth git-credential' >/dev/null 2>&1 || true
    fi
  '';

  systemd.tmpfiles.rules = [
    "d /persist/etc 0755 root root -"
    "d /persist/etc/ssh 0755 root root -"
  ];

  local.impermanence = {
    enable = true;
    extraSystemDirectories = [
      "/var/lib/systemd"
    ];
    extraUserDirectories = [
      ".npm-global"
    ];
    rotateBtrfsRoot.enable = false;
  };

  home-manager = {
    sharedModules = [
      inputs.sops-nix.homeManagerModules.sops
    ];

    extraSpecialArgs = {
      inherit inputs relativeRepo;
      systemHostName = config.networking.hostName;
    };

    users.deadbeef = {
      imports = [
        profiles.home-manager.claude-code
        profiles.home-manager.deepseek
        profiles.home-manager.pi
        profiles.home-manager.sops-install
      ];

      # Install the user's SOPS secrets during activation rather than relying on
      # the sops-nix user unit, which never starts on this VM: its .wants link
      # is created by this activation, after the user systemd manager computed
      # default.target, so the oneshot is skipped and every sops-backed env var
      # (DEEPSEEK_API_KEY, XFIELD_API_KEY, ...) is missing after a reboot. See
      # the profile for the full explanation.
      local.sopsInstall.enable = true;

      sops = {
        defaultSopsFile = relativeRepo.sourcePath "secrets/s-agents.yaml";
        age.sshKeyPaths = [ "/home/deadbeef/.ssh/id_ed25519" ];
      };

      # zsh for this host is owned by the NixOS profile
      # (profiles.nixos.shell.zsh-prompt, pulled in by nixos-shell-host/common),
      # exactly like the laptops and other impermanence hosts. Enabling zsh in
      # home-manager here made HM own ~/.zshrc as a generated link; on an
      # ephemeral (tmpfs) root an empty ~/.zshrc exists before the activation,
      # and HM's checkLinkTargets refused to clobber it, aborting the WHOLE
      # activation -- no sops secret, no .zshenv, keyless agent CLIs after every
      # reboot. HM does not need to manage zsh for any of this host's purposes
      # (the deepseek profile writes ~/.zshenv and ~/.profile directly via
      # home.file), so let the NixOS zsh own the shell and stop the collision.
      home.stateVersion = "26.05";

      # The eval watcher rebases this host's checkout (`git pull --rebase
      # --autostash origin main`), so a local commit that has not been pushed
      # must be re-created by git. Without a committer identity that commit
      # fails -- "Committer identity unknown" -- and git leaves CHERRY_PICK_HEAD
      # plus staged changes behind, which then makes every later pull die with
      # "You have not concluded your cherry-pick". Own the identity here, the
      # same way home-manager/l-esp does, so it survives a rebuild and is not
      # left to whichever script happened to pass `-c user.name`.
      programs.git = {
        enable = true;
        signing.format = null;
        settings.user = {
          name = "esp0xdeadbeef";
          email = "esp0xdeadbeef@gmail.com";
        };
      };
    };
  };

  virtualisation = {
    cores = lib.mkDefault 8;
    memorySize = lib.mkForce (300 * 1024);
    diskSize = lib.mkDefault (40 * 1024);
  };
}
