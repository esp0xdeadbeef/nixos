{ config
, lib
, pkgs
, ...
}:

let
  cfg = config.local.ssh.authorizedKeysCleanup;
  persistPath = cfg.persistPath;

  generatedEntries = lib.filterAttrs
    (
      name: entry:
        lib.hasPrefix "ssh/authorized_keys.d/" name && (entry ? source)
    )
    config.environment.etc;

  generatedKeysDir = pkgs.linkFarm "authorized-keys-store" (
    lib.mapAttrsToList
      (
        name: entry:
          {
            name = lib.removePrefix "ssh/authorized_keys.d/" name;
            path = entry.source;
          }
      )
      generatedEntries
  );

  normalUsers = lib.filter
    (
      name: name != "root" && (config.users.users.${name}.isNormalUser or false)
    )
    (builtins.attrNames config.users.users);

  keysFor = user: config.users.users.${user}.openssh.authorizedKeys.keys or [ ];
  deadbeefKeys = keysFor "deadbeef";
  rootKeys = keysFor "root";

  opensshEnabled = config.services.openssh.enable or false;
  permitRootLogin = config.services.openssh.settings.PermitRootLogin or "no";
  rootLoginAllowed = opensshEnabled && permitRootLogin != "no";

  deadbeefStoreKey = generatedEntries ? "ssh/authorized_keys.d/deadbeef" && deadbeefKeys != [ ];
  rootStoreKey = generatedEntries ? "ssh/authorized_keys.d/root" && rootKeys != [ ];

  declarativePrimary = deadbeefStoreKey || (rootLoginAllowed && rootStoreKey);
  usersWithDeclarativeKeys = lib.filter
    (
      user: generatedEntries ? "ssh/authorized_keys.d/${user}"
    )
    (normalUsers ++ lib.optional (rootStoreKey || !rootLoginAllowed) "root");

  cleanupScript = pkgs.writeShellScript "ssh-authorized-keys-cleanup" ''
    export PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep ]}:"$PATH"
    export PERSIST_PATH=${lib.escapeShellArg persistPath}
    export STORE_DIR=${lib.escapeShellArg (toString generatedKeysDir)}
    export ETC_SSH_DIR=/etc/ssh
    export HOME_ROOT=/home
    export ROOT_HOME=/root
    export ROOT_LOGIN_ALLOWED=${if rootLoginAllowed then "true" else "false"}
    exec ${pkgs.bash}/bin/bash ${pkgs.writeText "ssh-authorized-keys-cleanup.sh" (builtins.readFile ./authorized-keys-cleanup.sh)}
  '';
in
{
  options.local.ssh.authorizedKeysCleanup = {
    enable = lib.mkEnableOption "remove imperative/persisted SSH authorized_keys overrides";

    persistPath = lib.mkOption {
      type = lib.types.str;
      default = "/persist";
      description = "Persistent root that may hold stale authorized_keys copies.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = declarativePrimary;
        message = ''
          local.ssh.authorizedKeysCleanup removes manual/persisted
          authorized_keys files, but there is no declarative store fallback for
          deadbeef (or for root when root login is enabled). Refusing to enable
          cleanup without a declarative store key set.
        '';
      }
    ];

    system.activationScripts.cleanupAuthorizedKeys = lib.stringAfter [ "etc" ] ''
      ${cleanupScript}
    '';

    # Keep boot-time tmpfiles from preserving the persisted authorized_keys
    # files, only for users that have a declarative store key file (or root
    # when root login is disabled / declaratively keyed). Unknown users stay
    # untouched so the same lockout guard as the activation script applies.
    systemd.tmpfiles.rules = lib.flatten (
      lib.map
        (user: [
          "r ${persistPath}/home/${user}/.ssh/authorized_keys"
          "r /home/${user}/.ssh/authorized_keys"
        ])
        (lib.filter (user: user != "root") usersWithDeclarativeKeys)
      ++ lib.optionals (builtins.elem "root" usersWithDeclarativeKeys) [
        "r ${persistPath}/root/.ssh/authorized_keys"
        "r /root/.ssh/authorized_keys"
      ]
    );
  };
}
