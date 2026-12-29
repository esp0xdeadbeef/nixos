{ config
, lib
, pkgs
, ...
}:

let
  cfg = config.local.impermanence;
  isWorkstationHost = lib.hasPrefix "l-" config.networking.hostName;

  persistenceType = lib.types.listOf lib.types.anything;

  locatedbFile = {
    file = "/var/cache/locatedb";
    parentDirectory.mode = "u=rwx,g=rx,o=";
  };

  privateDir = {
    directory = "/var/lib/private";
    mode = "0700";
  };

  rootHomeDir = {
    directory = "/root";
    mode = "0700";
  };

  ollamaPrivateDir = {
    directory = "/var/lib/private/ollama";
    mode = "0700";
  };

  colordDir = mode: {
    directory = "/var/lib/colord";
    user = "colord";
    group = "colord";
    inherit mode;
  };

  secureUserDirs = [
    {
      directory = ".gnupg";
      mode = "0700";
    }
    {
      directory = ".ssh";
      mode = "0700";
    }
    {
      directory = ".local/share/keyrings";
      mode = "0700";
    }
  ];

  getPkgName = pkg: pkg.pname or (lib.getName pkg);

  # Merged persistence requirements declared by feature modules through
  # `local.impermanence.contributions.<name>`. Collected here once so feature
  # discovery never reads systemPackages of another module.
  contributionValues = lib.attrValues cfg.contributions;

  contributionOf = attr: lib.unique (lib.concatMap (c: c.${attr} or [ ]) contributionValues);

  contributedUserDirectories = contributionOf "userDirectories";
  contributedUserFiles = contributionOf "userFiles";
  contributedNoCowUserDirectories = contributionOf "noCowUserDirectories";
  contributedSystemDirectories = contributionOf "systemDirectories";
  contributedSystemFiles = contributionOf "systemFiles";
  contributedTmpfiles = contributionOf "tmpfiles";

  # Every no-COW directory must also be a persisted directory: the no-COW rules
  # only pre-create the store path and set `+C` on it, the bind mount itself
  # comes from `userDirectories`. A no-COW entry that is not there would create
  # dead state under the store and silently drop the mount it was meant for.
  contributedNoCowWithoutDirectory = lib.subtractLists
    contributedUserDirectories
    contributedNoCowUserDirectories;

  # A relative home path cannot be persisted both as a file and as a directory.
  contributedUserFileAndDirectory = lib.intersectLists contributedUserFiles contributedUserDirectories;

  homePackages =
    lib.attrByPath
      [
        "home-manager"
        "users"
        cfg.primaryUser
        "home"
        "packages"
      ]
      [ ]
      config;

  homeManagerUsers = config.home-manager.users or { };

  installedPackageNames = map getPkgName (config.environment.systemPackages ++ homePackages);

  hasPackage = packageNames: lib.any (name: lib.elem name installedPackageNames) packageNames;

  hasFish =
    (config.programs.fish.enable or false)
    || lib.any
      (userConfig: userConfig.programs.fish.enable or false)
      (lib.attrValues homeManagerUsers);

  fishUserDirs = lib.optionals hasFish [
    ".local/share/fish"
    ".config/fish"
  ];

  aercUserDirs = lib.optionals (hasPackage [ "aerc" ]) [
    ".config/aerc"
    ".local/share/aerc"
    ".local/state/aerc"
  ];

  gearyUserDirs = lib.optionals (hasPackage [ "geary" ]) [
    ".config/geary"
    ".local/share/geary"
    ".cache/geary"
  ];

  # Hosts that enable local.llmClients.agents persist their agent config
  # directories (e.g. ~/.pi, ~/.claude, ~/.codex). Hosts without the module
  # fall back to empty lists, so the lookup must stay tolerant via attrByPath.
  selectedLlmAgentPackageNames =
    lib.attrByPath
      [
        "local"
        "llmClients"
        "agents"
        "packageNames"
      ]
      [ ]
      config;

  selectedLlmAgentPersistence =
    lib.attrByPath
      [
        "local"
        "llmClients"
        "agents"
        "persistence"
      ]
      { }
      config;

  normalUserNames = lib.filter
    (
      name: name != "root" && (config.users.users.${name}.isNormalUser or false)
    )
    (lib.attrNames config.users.users);

  userGroup = user: config.users.users.${user}.group or "users";

  hasDiscordClient = hasPackage [
    "discord"
    "discord-canary"
    "discord-ptb"
    "legcord"
    "vesktop"
    "webcord"
  ];

  hasBurp = hasPackage [
    "burpsuite"
    "burp"
  ];

  hasZap = hasPackage [
    "zap"
    "zaproxy"
  ];

  hasContinue = hasPackage [
    "vscode-extension-Continue-continue"
    "vscode-extension-continue-continue"
    "continue"
  ];

  hasThunderbird =
    hasPackage [ "thunderbird" ]
    || lib.any
      (userConfig: userConfig.programs.thunderbird.enable or false)
      (lib.attrValues homeManagerUsers);

  hasVirtualMachines =
    (config.virtualisation.libvirtd.enable or false)
    || hasPackage [
      "virt-manager"
      "quickemu"
    ];

  hasLxc =
    (config.virtualisation.lxc.enable or false)
    || (config.virtualisation.incus.enable or false)
    || hasPackage [
      "lxc"
      "incus"
    ];

  hasContainerState =
    hasLxc
    || (config.virtualisation.podman.enable or false)
    || (config.virtualisation.docker.enable or false);

  desktopAppDirs =
    lib.optionals
      (hasPackage [
        "1password-gui"
        "1password"
      ])
      [
        ".config/1Password"
      ]
    ++ lib.optionals (hasPackage [ "vscode" ]) [
      ".config/Code"
      ".vscode"
    ]
    ++ lib.optionals (hasPackage [ "vscodium" ]) [
      ".config/VSCodium"
      ".vscode-oss"
    ]
    ++ lib.optionals (hasPackage [ "signal-desktop" ]) [
      ".config/Signal"
    ]
    ++ lib.optionals (hasPackage [ "chromium" ]) [
      ".config/chromium"
    ]
    ++ lib.optionals
      (hasPackage [
        "CopyQ"
        "copyq"
      ]) [
      ".config/copyq"
      ".local/share/copyq"
    ]
    ++ lib.optionals (hasPackage [ "google-chrome" ]) [
      ".config/google-chrome"
      ".pki/nssdb"
    ]
    ++
    lib.optionals
      (hasPackage [
        "maestral"
        "maestral-gui"
        "maestral-qt"
      ])
      [
        ".config/maestral"
        ".local/share/maestral"
      ]
    ++ lib.optionals (hasPackage [ "obsidian" ]) [
      ".config/obsidian"
    ]
    ++ lib.optionals (hasPackage [ "qbittorrent" ]) [
      ".config/qBittorrent"
    ]
    ++ lib.optionals (hasPackage [ "remmina" ]) [
      ".local/share/remmina"
      ".config/freerdp/server"
      ".config/remmina"
      ".cache/remmina"
    ]
    ++ lib.optionals (hasPackage [ "slack" ]) [
      ".config/slack"
    ]
    ++ lib.optionals (hasPackage [ "spotify" ]) [
      ".config/spotify"
    ]
    ++ lib.optionals (hasPackage [ "spotify-player" ]) [
      ".config/spotify-player"
    ]
    ++ lib.optionals (hasPackage [ "teams-for-linux" ]) [
      ".config/teams-for-linux"
    ]
    ++
    lib.optionals
      (hasPackage [
        "zoom-us"
        "zoom"
      ])
      [
        ".config/zoom"
      ]
    ++ lib.optionals (hasPackage [ "lmstudio" ]) [
      ".lmstudio"
    ]
    ++ lib.optionals (hasPackage [ "mitmproxy" ]) [
      ".mitmproxy"
    ]
    ++
    lib.optionals
      (hasPackage [
        "firefox"
        "librewolf"
        "zen"
        "zen-browser"
      ])
      [
        ".mozilla"
      ]
    ++ lib.optionals hasThunderbird [
      ".thunderbird"
    ]
    ++ lib.optionals (hasPackage [ "quickemu" ]) [
      ".quickget"
    ];

  llmAgentDirs = lib.unique (
    lib.concatMap
      (
        name:
          selectedLlmAgentPersistence.${name}.directories or [ ]
      )
      selectedLlmAgentPackageNames
  );

  llmAgentFiles = lib.unique (
    lib.concatMap
      (
        name:
          selectedLlmAgentPersistence.${name}.files or [ ]
      )
      selectedLlmAgentPackageNames
  );

  discordClientDirs = [
    ".config/discord"
    ".config/Discord"
    ".config/discordcanary"
    ".config/discordptb"
    ".config/legcord"
    ".cache/discord"
    ".cache/Discord"
    ".local/share/discord"
    ".local/share/Discord"
  ];

  containerStateDirs = lib.optionals hasContainerState [
    ".local/share/containers"
  ];

  workstationUserDirs = [
    "pentest"
    "firefox-pentest-profile"
    "Documents"
    "Music"
    "Pictures"
    "Videos"
    ".local/share/PrismLauncher"
    ".config/autorandr"
    ".config/kdeconnect"
    ".config/rclone"
  ]
  ++ lib.optionals hasContinue [
    ".continue"
  ]
  ++ lib.optionals hasBurp [
    ".BurpSuite"
    ".java/.userPrefs/burp"
  ]
  ++ lib.optionals hasZap [
    ".ZAP/plugin"
  ];

  noCowUserDirs = lib.unique (
    llmAgentDirs
    ++ (lib.optionals hasDiscordClient discordClientDirs)
    ++ containerStateDirs
    ++ desktopAppDirs
    ++ contributedNoCowUserDirectories
  );

  spotifyPlayerFiles = lib.optionals (hasPackage [ "spotify-player" ]) [
    ".cache/spotify-player/credentials.json"
    ".cache/spotify-player/user_client_token.json"
  ];

  spotifyPlayerTmpfiles = lib.optionals (hasPackage [ "spotify-player" ]) (
    lib.concatMap
      (
        user:
        let
          group = userGroup user;
        in
        [
          "d /home/${user}/.cache/spotify-player 0700 ${user} ${group} -"
          "d ${cfg.persistPath}/home/${user}/.cache/spotify-player 0700 ${user} ${group} -"
        ]
      )
      normalUserNames
  );

  generatedSshEtcEntries = lib.filterAttrs
    (
      name: entry: lib.hasPrefix "ssh/" name && (entry ? source)
    )
    config.environment.etc;

  generatedSshEtcTmpfiles =
    [
      "d ${cfg.persistPath}/etc/ssh/authorized_keys.d 0755 root root -"
    ]
    ++ lib.mapAttrsToList
      (
        name: entry:
          if lib.hasPrefix "ssh/authorized_keys.d/" name then
            "C+ ${cfg.persistPath}/etc/${name} 0644 root root - ${entry.source}"
          else
            "L+ ${cfg.persistPath}/etc/${name} - - - - ${entry.source}"
      )
      generatedSshEtcEntries;

  generatedSshEtcActivation = lib.concatStringsSep "\n" (
    lib.mapAttrsToList
      (
        name: entry:
          let
            persistTarget = "${cfg.persistPath}/etc/${name}";
            liveTarget = "/etc/${name}";
            installTarget =
              target: ''
                install -d -m 0755 "$(dirname ${lib.escapeShellArg target})"
                install -m 0644 ${lib.escapeShellArg entry.source} ${lib.escapeShellArg target}
              '';
            linkTarget =
              target: ''
                install -d -m 0755 "$(dirname ${lib.escapeShellArg target})"
                ln -sfn ${lib.escapeShellArg entry.source} ${lib.escapeShellArg target}
              '';
            materialize =
              if lib.hasPrefix "ssh/authorized_keys.d/" name then installTarget else linkTarget;
          in
          ''
            ${materialize persistTarget}
            ${materialize liveTarget}
          ''
      )
      generatedSshEtcEntries
  );

  sharedUserDirectories = [
    "github"
    ".local/share/nvim"
    ".local/share/direnv"
    ".config/gh"
    ".config/nix"
    ".config/sops"
    ".cache/nix-index"
    # Per-user oh-my-zsh cache (completions and the shared-for-reboot
    # compinit dump).  A per-user directory keeps compaudit happy and avoids
    # the cross-user ownership fight of a shared /persist/var/cache cache.
    ".cache/oh-my-zsh"
  ]
  ++ aercUserDirs
  ++ gearyUserDirs
  ++ fishUserDirs
  ++ lib.optionals hasVirtualMachines [
    "vms"
    "vms/isos"
    "vms/disks"
    "vms/nvrams"
    ".config/libvirt/qemu"
  ]
  ++ lib.optionals hasLxc [
    ".local/share/lxc"
  ]
  ++ containerStateDirs
  ++ lib.optionals isWorkstationHost workstationUserDirs
  ++ desktopAppDirs
  ++ llmAgentDirs
  ++ lib.optionals hasDiscordClient discordClientDirs
  ++ secureUserDirs
  ++ contributedUserDirectories
  ++ cfg.extraUserDirectories;

  sharedUserFiles = [
    ".local/state/wireplumber/default-nodes"
    ".screenrc"
    ".zsh_history"
    ".aliases"
  ]
  ++ lib.optionals hasZap [
    ".ZAP/config.xml"
  ]
  ++ spotifyPlayerFiles
  ++ llmAgentFiles
  ++ contributedUserFiles
  ++ cfg.extraUserFiles;

  sharedUserPersistence = lib.genAttrs normalUserNames (_user: {
    directories = sharedUserDirectories;
    files = sharedUserFiles;
  });

  sharedUserTmpfiles = lib.concatMap
    (
      user:
      let
        group = userGroup user;
      in
      [
        "d /home/${user}/.cache 0755 ${user} ${group} -"
        "d ${cfg.persistPath}/home/${user}/.cache 0755 ${user} ${group} -"
        "d /home/${user}/.cache/nix-index 0755 ${user} ${group} -"
        "d ${cfg.persistPath}/home/${user}/.cache/nix-index 0755 ${user} ${group} -"
      ]
      ++ lib.optionals hasVirtualMachines [
        "d ${cfg.persistPath}/home/${user}/vms/disks 0755 ${user} ${group} -"
        "h ${cfg.persistPath}/home/${user}/vms/disks - - - - +C"
      ]
      ++ lib.optionals hasLxc [
        "d ${cfg.persistPath}/home/${user}/.local/share/lxc 0755 ${user} ${group} -"
        "h ${cfg.persistPath}/home/${user}/.local/share/lxc - - - - +C"
      ]
    )
    normalUserNames;

  touchedUserTmpfiles = lib.concatMap
    (
      user:
      let
        group = userGroup user;
      in
      [
        "f ${cfg.persistPath}/home/${user}/.zshrc 0644 ${user} ${group} -"
      ]
    )
    normalUserNames;

  noCowUserTmpfiles = lib.concatMap
    (
      user:
      lib.concatMap
        (
          dir:
          let
            path = "${cfg.persistPath}/home/${user}/${dir}";
            group = userGroup user;
          in
          [
            "d ${path} 0700 ${user} ${group} -"
            "h ${path} - - - - +C"
          ]
        )
        noCowUserDirs
    )
    normalUserNames;
in
{
  imports = [ ./rotate.nix ../ssh/authorized-keys-cleanup.nix ];

  options.local.impermanence = {
    enable = lib.mkEnableOption "shared impermanence defaults";

    persistPath = lib.mkOption {
      type = lib.types.str;
      default = "/persist";
      description = "Persistent root used by impermanence.";
    };

    primaryUser = lib.mkOption {
      type = lib.types.str;
      default = "deadbeef";
      description = "Interactive user whose home state is persisted.";
    };

    rootMapperName = lib.mkOption {
      type = lib.types.str;
      default = "crypted";
      description = "Mapped LUKS device that contains the btrfs root subvolumes.";
    };

    rotateBtrfsRoot.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Rotate the ephemeral btrfs /root subvolume during initrd.";
    };

    colordMode = lib.mkOption {
      type = lib.types.str;
      default = "u=rwx,g=rx,o=";
      description = "Mode for the persisted colord state directory.";
    };

    extraTmpfiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional tmpfiles rules for persistent paths.";
    };

    extraSystemDirectories = lib.mkOption {
      type = persistenceType;
      default = [ ];
      description = "Additional system directories persisted under persistPath.";
    };

    extraSystemFiles = lib.mkOption {
      type = persistenceType;
      default = [ ];
      description = "Additional system files persisted under persistPath.";
    };

    extraUserDirectories = lib.mkOption {
      type = persistenceType;
      default = [ ];
      description = "Additional primary-user directories persisted under persistPath.";
    };

    extraUserFiles = lib.mkOption {
      type = persistenceType;
      default = [ ];
      description = "Additional primary-user files persisted under persistPath.";
    };

    contributions = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            userDirectories = lib.mkOption {
              type = persistenceType;
              default = [ ];
              description = ''
                Home-relative directories that this feature needs to survive root
                rotation. Applied to every normal (non-root) user, not only to
                `local.impermanence.primaryUser`.
              '';
            };

            userFiles = lib.mkOption {
              type = persistenceType;
              default = [ ];
              description = ''
                Home-relative files that this feature needs to survive root
                rotation. Applied to every normal (non-root) user, not only to
                `local.impermanence.primaryUser`.
              '';
            };

            noCowUserDirectories = lib.mkOption {
              type = persistenceType;
              default = [ ];
              description = ''
                Subset of `userDirectories` whose persistent-store copy is marked
                no-COW (`chattr +C`). Large, mutable stores -- Steam libraries,
                browser caches, container storage -- want this. Listing a path
                here without also listing it in `userDirectories` is an
                evaluation error.
              '';
            };

            systemDirectories = lib.mkOption {
              type = persistenceType;
              default = [ ];
              description = "Absolute system directories this feature needs to survive root rotation.";
            };

            systemFiles = lib.mkOption {
              type = persistenceType;
              default = [ ];
              description = "Absolute system files this feature needs to survive root rotation.";
            };

            tmpfiles = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                Extra systemd-tmpfiles rules this feature needs, e.g. to
                pre-create a persistent-store directory with a specific owner.
              '';
            };
          };
        }
      );
      default = { };
      description = ''
        Persistence requirements declared by feature modules.

        A module that owns persistent state declares it here, instead of the
        impermanence profile guessing its presence from `config.environment.systemPackages`
        or from another module's options. The profile only consumes the merged
        contributions, so enabling a feature is enough to persist what it needs
        and no other module has to know that the feature exists.

        User-scoped paths are applied to every normal (non-root) user; system
        paths are absolute. See `profiles/nixos/gaming/steam.nix` for an example.
      '';
    };

  };

  config = lib.mkIf cfg.enable {
    local.ssh.authorizedKeysCleanup.enable = lib.mkDefault true;

    assertions = [
      {
        assertion = contributedNoCowWithoutDirectory == [ ];
        message = ''
          local.impermanence.contributions declares no-COW user directories that are
          not also listed in `userDirectories`:
          ${lib.concatMapStringsSep "\n" (d: "  - ${d}") contributedNoCowWithoutDirectory}

          `noCowUserDirectories` only pre-creates the persistent-store path and
          marks it no-COW; the bind mount comes from `userDirectories`. Add these
          to that list, or remove them from `noCowUserDirectories`.
        '';
      }
      {
        assertion = contributedUserFileAndDirectory == [ ];
        message = ''
          local.impermanence.contributions declares the same home path both as a
          persisted file and as a persisted directory:
          ${lib.concatMapStringsSep "\n" (d: "  - ${d}") contributedUserFileAndDirectory}
        '';
      }
    ];

    fileSystems.${cfg.persistPath}.neededForBoot = true;
    fileSystems."/nix".neededForBoot = true;

    programs.fuse.userAllowOther = true;
    environment.systemPackages = with pkgs; [ btrfs-progs ];

    systemd.services.sshd-keygen = lib.mkIf config.services.openssh.enable {
      requires = [ "etc-ssh.mount" ];
      after = [ "etc-ssh.mount" ];
    };

    systemd.services.sshd = lib.mkIf config.services.openssh.enable {
      requires = [ "etc-ssh.mount" ];
      after = [ "etc-ssh.mount" ];
    };

    system.activationScripts.persistGeneratedSshEtc = lib.mkIf (generatedSshEtcEntries != { }) (
      lib.stringAfter [ "etc" ] ''
        ${generatedSshEtcActivation}
      ''
    );

    # systemd-tmpfiles refuses to touch paths below a persistent root that is
    # owned by a non-root user ("Detected unsafe path transition ..."), so a
    # single accidental `chown -R deadbeef /persist` silently disables every
    # rule below it.  Reassert the mountpoint root first; tmpfiles processes
    # lines in order, and the child rules are then allowed to adjust their own
    # directories (e.g. /persist/var/cache back to 0755 so every user can
    # traverse it).
    systemd.tmpfiles.rules = [
      "d ${cfg.persistPath} 0755 root root -"
      "d ${cfg.persistPath}/var 0755 root root -"
      "d ${cfg.persistPath}/etc 0755 root root -"
      "d ${cfg.persistPath}/etc/ssh 0755 root root -"
      "d ${cfg.persistPath}/var/cache 0755 root root -"
      "d /mnt/current_pentest 0755 root root -"
      "d ${cfg.persistPath}/var/lib/libvirt/images 0711 root root -"
      "h ${cfg.persistPath}/var/lib/libvirt/images - - - - +C"
    ]
    ++ sharedUserTmpfiles
    ++ touchedUserTmpfiles
    ++ spotifyPlayerTmpfiles
    ++ noCowUserTmpfiles
    ++ generatedSshEtcTmpfiles
    ++ contributedTmpfiles
    ++ cfg.extraTmpfiles;

    environment.persistence.${cfg.persistPath} = {
      enable = true;
      hideMounts = true;

      directories = [
        rootHomeDir
        privateDir
        ollamaPrivateDir
        "/var/log"
        "/var/lib/bluetooth"
        "/var/lib/chrony"
        "/var/lib/nixos"
        "/var/lib/systemd/coredump"
        "/var/lib/systemd/timers"
        "/var/lib/systemd/timesync"
        "/etc/ssh"
        "/etc/NetworkManager/system-connections"
        "/var/lib/libvirt"
        (colordDir cfg.colordMode)
      ]
      ++ lib.optionals (config.boot.lanzaboote.enable or false) [
        "/var/lib/sbctl"
      ]
      ++ contributedSystemDirectories
      ++ cfg.extraSystemDirectories;

      files = [
        "/etc/machine-id"
        locatedbFile
      ]
      ++ contributedSystemFiles
      ++ cfg.extraSystemFiles;

      users = sharedUserPersistence;
    };
  };
}
