{ config
, lib
, mailboxSets ? null
, name
, pkgs
, ...
}:
let
  cfg = config.profiles.mail.server;
  hostName = config.networking.hostName or name;
  networkAddressesUnit = cfg.networkAddress.unit;
  mailRuntimeConfigService = "${hostName}-mail-runtime-config";
  mailRuntimeConfigUnit = "${mailRuntimeConfigService}.service";
  rspamdRuntimeConfigService = "${hostName}-rspamd-runtime-config";
  sharedSubscriptionsService = "${hostName}-mail-shared-subscriptions";
  mailRetentionService = "${hostName}-mail-retention";
  daneTlsaCheckService = "${hostName}-mail-dane-tlsa-check";
  retentionMaxDays = cfg.retention.maxDays;

  runtimeRoot = cfg.runtimeRoot;
  postfixRuntimeDir = "${runtimeRoot}/mail/postfix";
  dovecotRuntimeDir = "${runtimeRoot}/mail/dovecot";
  rspamdRuntimeDir = "${runtimeRoot}/mail/rspamd";
  publishedLocalpartsFile = "${rspamdRuntimeDir}/published-localparts";
  mailTlsFullchainPath = cfg.tls.fullchainPath;
  mailTlsKeyPath = cfg.tls.keyPath;
  sharedSenderLoginMap = "${postfixRuntimeDir}/shared-vaccounts";
  trashFirstSieveScript = pkgs.runCommandLocal "dovecot-trash-first.sieve" { } ''
    mkdir -p $out
    cp ${./rules/trash-first.sieve} $out/trash-first.sieve
  '';
  trashFirstSieveBinDir = "/var/lib/dovecot/sieve-bin";

  mailEnvPath = config.sops.secrets.${cfg.mailEnvSecretName}.path;
  networkAddressEnvPath = config.sops.secrets.${cfg.networkAddress.secretName}.path;
  mailSecretEnvRefs = mailboxSets.envSecretRefs;
  mailboxSetEnvPaths = mailboxSetEnvPathsConfig.paths;
  mailboxSetEnvPathList = mailboxSetEnvPathsConfig.pathList;
  mailboxSetEnvPathsConfig = mailboxSets.mkEnvPaths {
    inherit config lib pkgs;
    name = "${hostName}-mailbox-set-env-paths";
    secretRefs = mailboxSets.mailboxSetEnvSecretRefs;
  };
  mailAccountEnvPaths = mailAccountEnvPathsConfig.paths;
  mailAccountEnvPathList = mailAccountEnvPathsConfig.pathList;
  mailAccountEnvPathsConfig = mailboxSets.mkEnvPaths {
    inherit config lib pkgs;
    name = "${hostName}-mail-account-env-paths";
    secretRefs = mailboxSets.mailAccountEnvSecretRefs;
  };

  waitForReadableFiles = label: paths: ''
    for path in ${lib.concatMapStringsSep " " lib.escapeShellArg paths}; do
      until [ -r "$path" ]; do
        echo "${label}: waiting for readable file: $path" >&2
        sleep 1
      done
    done
  '';

  renderMailRuntime = import ./render-runtime.nix {
    inherit
      dovecotRuntimeDir
      hostName
      lib
      mailAccountEnvPathList
      mailEnvPath
      mailboxSetEnvPathList
      mailTlsFullchainPath
      mailTlsKeyPath
      networkAddressEnvPath
      pkgs
      postfixRuntimeDir
      publishedLocalpartsFile
      sharedSenderLoginMap
      ;
    outboundPublicBind = cfg.outboundPublicBind;
    domainLocalCatchall = cfg.domainLocalCatchall;
  };

  syncSharedMailSubscriptions = import ./shared-subscriptions.nix {
    inherit
      cfg
      hostName
      lib
      mailAccountEnvPathList
      mailEnvPath
      mailboxSetEnvPathList
      pkgs
      sharedSenderLoginMap
      ;
  };

  applyMailRetention = import ./retention.nix {
    inherit
      hostName
      lib
      mailAccountEnvPathList
      mailboxSetEnvPathList
      pkgs
      retentionMaxDays
      ;
  };

  verifyDaneTlsa = import ./dane-tlsa-check.nix {
    inherit
      hostName
      lib
      mailTlsFullchainPath
      pkgs
      postfixRuntimeDir
      ;
  };

  commonSubmissionOptions = {
    smtpd_tls_security_level = "encrypt";
    smtpd_sasl_auth_enable = "yes";
    smtpd_sasl_type = "dovecot";
    smtpd_sasl_path = "/run/dovecot2/auth";
    smtpd_sasl_security_options = "noanonymous";
    smtpd_client_restrictions = "permit_sasl_authenticated,reject";
    smtpd_sender_restrictions = "reject_sender_login_mismatch";
    smtpd_recipient_restrictions = "reject_non_fqdn_recipient,reject_unknown_recipient_domain,permit_sasl_authenticated,reject";
    milter_macro_daemon_name = "ORIGINATING";
  };

  postfixTls12CipherList = lib.concatStringsSep ":" [
    "ECDHE-ECDSA-AES256-GCM-SHA384"
    "ECDHE-ECDSA-CHACHA20-POLY1305"
    "ECDHE-ECDSA-AES128-GCM-SHA256"
    "@STRENGTH"
    "@SECLEVEL=2"
  ];
in
{
  options.profiles.mail.server = {
    enable = lib.mkEnableOption "SOPS-backed Postfix and Dovecot virtual mail server";

    sopsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "SOPS file containing the mail server runtime env secret.";
    };

    mailEnvSecretName = lib.mkOption {
      type = lib.types.str;
      default = "mail/server/env";
      description = "SOPS secret key containing MAIL_* server env variables.";
    };

    runtimeRoot = lib.mkOption {
      type = lib.types.str;
      default = "/run/${config.networking.hostName}";
      description = "Runtime root for generated mail maps and Dovecot passwd files.";
    };

    sharedNamespacePrefix = lib.mkOption {
      type = lib.types.str;
      default = "s";
      description = "Visible IMAP shared namespace prefix.";
    };

    sharedNamespaceIncludeDomain = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether shared mailbox names include the owner domain, yielding s/example.com/name instead of s/name.";
    };

    sharedExplicitInbox = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether shared INBOXes are visible as s/example.com/name/INBOX instead of s/example.com/name.";
    };

    sharedInheritInboxAcl = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether Dovecot should use INBOX ACLs as defaults for shared child mailboxes.";
    };

    sharedSubscriptions = {
      service = {
        wantedBy = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "multi-user.target" ];
          description = "Systemd targets that should directly start the Dovecot shared mailbox ACL projection sync.";
        };

        startWithDovecot = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether Dovecot should automatically start the shared mailbox ACL projection sync after it starts.";
        };
      };

      timer = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether to refresh Dovecot shared mailbox ACL projections from a timer.";
        };

        onBootSec = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = "2min";
          description = "Delay after boot before refreshing Dovecot shared mailbox ACL projections.";
        };

        onUnitActiveSec = lib.mkOption {
          type = lib.types.nullOr lib.types.str;
          default = "15min";
          description = "Periodic interval for refreshing Dovecot shared mailbox ACL projections.";
        };
      };
    };

    outboundPublicBind = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Bind outbound SMTP to PUBLIC_IPV4/WEB_IPV6 from the network env.
        Disable for workloads that relay over an overlay network (the k3s
        mail pod relays through s-gamma and can be rescheduled between nodes,
        so binding a node's public address would break the surviving node).
      '';
    };

    domainLocalCatchall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Expand each hosted domain's catchall within that domain instead of
        redirecting it to the first hosted domain. Leave off where the legacy
        cross-domain catchall is still expected.
      '';
    };

    trashFirst = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Deliver new inbound mail into Trash before classification (Trash-first
        arrival). A Dovecot Sieve script files every LMTP delivery into Trash;
        the classifier promotes messages to Inbox or a Sorted folder on the
        next run. Nothing is rejected, bounced or expunged.
      '';
    };

    networkAddress = {
      secretName = lib.mkOption {
        type = lib.types.str;
        default = "network/address_env";
        description = "SOPS secret key containing network address env variables.";
      };

      unit = lib.mkOption {
        type = lib.types.str;
        default = "${config.networking.hostName}-network-addresses.service";
        description = "Systemd unit that renders or applies runtime network address data.";
      };
    };

    tls = {
      fullchainPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Runtime fullchain path for SMTP and IMAP TLS.";
      };

      keyPath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Runtime private key path for SMTP and IMAP TLS.";
      };
    };

    daneTlsaCheck = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether to verify that every hosted domain's published _25._tcp TLSA record matches the live mail leaf certificate.";
      };

      timer = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether to re-run the DANE/TLSA consistency check periodically in addition to after each certificate refresh.";
        };

        onCalendar = lib.mkOption {
          type = lib.types.str;
          default = "*-*-* 05:10:00";
          description = "Calendar interval for the periodic DANE/TLSA consistency check.";
        };
      };
    };

    retention = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether account-provided retention policies may permanently expunge messages.";
      };

      maxDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 30;
        description = "Maximum number of days any account-provided retention policy may keep messages.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = mailboxSets != null;
        message = "profiles.mail.server requires profiles.nixos.mail.mailbox-sets to be imported and enabled.";
      }
      {
        assertion = cfg.sopsFile != null;
        message = "profiles.mail.server.sopsFile must be set.";
      }
      {
        assertion = cfg.tls.fullchainPath != null && cfg.tls.keyPath != null;
        message = "profiles.mail.server.tls.fullchainPath and keyPath must be set.";
      }
      {
        assertion = cfg.sharedNamespacePrefix != "";
        message = "profiles.mail.server.sharedNamespacePrefix must be non-empty because Dovecot's private namespace already owns the empty prefix.";
      }
    ];

    users.groups.virtualMail = { };
    users.users.virtualMail = {
      isSystemUser = true;
      group = "virtualMail";
      home = "/var/vmail";
    };

    sops.secrets =
      {
        ${cfg.mailEnvSecretName} = {
          sopsFile = cfg.sopsFile;
          restartUnits = [
            mailRuntimeConfigUnit
            "postfix.service"
            "dovecot.service"
            "rspamd.service"
          ];
        };
      }
      // builtins.listToAttrs (
        map
          (secret: {
            inherit (secret) name;
            value = {
              inherit (secret) key sopsFile;
              restartUnits = [
                mailRuntimeConfigUnit
                "postfix.service"
                "dovecot.service"
                "rspamd.service"
              ];
            };
          })
          mailSecretEnvRefs
      );

    systemd.tmpfiles.rules = [
      "d ${runtimeRoot} 0755 root root -"
      "d ${runtimeRoot}/mail 0755 root root -"
      "d ${postfixRuntimeDir} 0750 root postfix -"
      "d ${dovecotRuntimeDir} 0750 root dovecot2 -"
      "d ${rspamdRuntimeDir} 0750 root rspamd -"
      "d /var/lib/postfix/data 0700 postfix postfix -"
      "z /var/lib/postfix/data 0700 postfix postfix -"
      "z /var/lib/postfix/data/master.lock 0600 postfix postfix -"
      "z /var/lib/postfix/data/prng_exch 0600 postfix postfix -"
      "d /var/vmail 0750 virtualMail virtualMail -"
      "d /var/lib/dovecot 0755 root root -"
      "d /var/lib/dovecot/db 0770 virtualMail virtualMail -"
      "Z /var/lib/dovecot/db - virtualMail virtualMail -"
    ]
    ++ lib.optionals cfg.trashFirst [
      "d ${trashFirstSieveBinDir} 0750 virtualMail virtualMail -"
    ];

    systemd.services.${mailRuntimeConfigService} = {
      description = "Render ${hostName} mail runtime maps from SOPS";
      after = [
        "postfix-setup.service"
        networkAddressesUnit
      ];
      requires = [
        "postfix-setup.service"
        networkAddressesUnit
      ];
      before = [
        "postfix.service"
        "dovecot.service"
      ];
      requiredBy = [
        "postfix.service"
        "dovecot.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "5min";
      };
      preStart = waitForReadableFiles "mail runtime" (
        [
          networkAddressEnvPath
          mailEnvPath
          mailTlsFullchainPath
          mailTlsKeyPath
        ]
        ++ mailboxSetEnvPaths
        ++ mailAccountEnvPaths
      );
      script = "${lib.getExe renderMailRuntime}";
    };

    systemd.services.${rspamdRuntimeConfigService} = {
      description = "Prepare ${hostName} rspamd runtime files";
      before = [ "rspamd.service" ];
      requiredBy = [ "rspamd.service" ];
      path = [ pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail

        install -d -m 0755 -o root -g root /var/dkim

        # One DKIM key pair is shared by every hosted domain (the published
        # mail._domainkey records are identical). Migrate an existing
        # per-domain key to the shared name if needed.
        if [ ! -e /var/dkim/mail.key ]; then
          for key in /var/dkim/*.mail.key; do
            [ -e "$key" ] || continue
            cp -a "$key" /var/dkim/mail.key
            break
          done
        fi

        if [ ! -e /var/dkim/mail.key ]; then
          echo "rspamd: no DKIM key found in /var/dkim" >&2
          exit 1
        fi

        chown rspamd:rspamd /var/dkim/mail.key
        chmod 0400 /var/dkim/mail.key
      '';
    };

    systemd.services.postfix = {
      after = [
        "dovecot.service"
        "rspamd.service"
        mailRuntimeConfigUnit
      ];
      requires = [
        "dovecot.service"
        mailRuntimeConfigUnit
      ];
      wants = [ "rspamd.service" ];
    };

    systemd.services.dovecot = {
      after = [ mailRuntimeConfigUnit ];
      requires = [ mailRuntimeConfigUnit ];
      wants = lib.optionals cfg.sharedSubscriptions.service.startWithDovecot [
        "${sharedSubscriptionsService}.service"
      ];
    };

    systemd.services.${sharedSubscriptionsService} = {
      description = "Sync Dovecot shared mailbox ACL projections";
      after = [
        "dovecot.service"
        mailRuntimeConfigUnit
      ];
      requires = [
        "dovecot.service"
        mailRuntimeConfigUnit
      ];
      wantedBy = cfg.sharedSubscriptions.service.wantedBy;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe syncSharedMailSubscriptions;
      };
    };

    systemd.timers.${sharedSubscriptionsService} = lib.mkIf cfg.sharedSubscriptions.timer.enable {
      description = "Refresh Dovecot shared mailbox ACL projections";
      wantedBy = [ "timers.target" ];
      timerConfig =
        {
          AccuracySec = "1min";
          Persistent = true;
        }
        // lib.optionalAttrs (cfg.sharedSubscriptions.timer.onBootSec != null) {
          OnBootSec = cfg.sharedSubscriptions.timer.onBootSec;
        }
        // lib.optionalAttrs (cfg.sharedSubscriptions.timer.onUnitActiveSec != null) {
          OnUnitActiveSec = cfg.sharedSubscriptions.timer.onUnitActiveSec;
        };
    };

    systemd.services.${mailRetentionService} = lib.mkIf cfg.retention.enable {
      description = "Apply Dovecot retention policies from SOPS mail account profiles";
      after = [
        "dovecot.service"
        mailRuntimeConfigUnit
      ];
      requires = [
        "dovecot.service"
        mailRuntimeConfigUnit
      ];
      preStart = waitForReadableFiles "mail retention" (
        mailboxSetEnvPaths ++ mailAccountEnvPaths
      );
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe applyMailRetention;
      };
    };

    systemd.timers.${mailRetentionService} = lib.mkIf cfg.retention.enable {
      description = "Run Dovecot mail retention policies";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 04:20:00";
        RandomizedDelaySec = "30min";
        Persistent = true;
      };
    };

    systemd.services.${daneTlsaCheckService} = lib.mkIf cfg.daneTlsaCheck.enable {
      description = "Verify hosted domain DANE TLSA records match the live mail leaf certificate";
      after = [
        mailRuntimeConfigUnit
        networkAddressesUnit
      ];
      requires = [ mailRuntimeConfigUnit ];
      preStart = waitForReadableFiles "dane tlsa check" [
        mailTlsFullchainPath
        "${postfixRuntimeDir}/vdomains"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe verifyDaneTlsa;
      };
    };

    systemd.timers.${daneTlsaCheckService} = lib.mkIf (cfg.daneTlsaCheck.enable && cfg.daneTlsaCheck.timer.enable) {
      description = "Periodic DANE TLSA consistency check";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.daneTlsaCheck.timer.onCalendar;
        RandomizedDelaySec = "15min";
        Persistent = true;
      };
    };

    services.postfix = {
      enable = true;
      enableSmtp = true;
      enableSubmission = true;
      enableSubmissions = true;

      settings.main = {
        myhostname = "localhost.invalid";
        mydestination = "";
        recipient_delimiter = "+";
        disable_vrfy_command = true;
        message_size_limit = 20971520;

        virtual_transport = "lmtp:unix:/run/dovecot2/dovecot-lmtp";
        lmtp_destination_recipient_limit = "1";

        smtpd_sasl_type = "dovecot";
        smtpd_sasl_path = "/run/dovecot2/auth";
        smtpd_sasl_auth_enable = true;
        smtpd_relay_restrictions = [
          "permit_mynetworks"
          "permit_sasl_authenticated"
          "reject_unauth_destination"
        ];
        smtpd_sender_restrictions = [
          "permit_mynetworks"
          "permit_sasl_authenticated"
          "reject_non_fqdn_sender"
          "reject_unknown_sender_domain"
        ];
        # reject_unknown_sender_domain answers 450 and, with the default
        # defer_if_permit, would still accept mail from a lookalike domain when
        # a later restriction permits it. Force a hard defer instead so a
        # sender domain with no usable MX/A record (throwaway spam domains with
        # broken DNS) never reaches the virtual alias catchall.
        unknown_address_tempfail_action = "defer";
        smtpd_helo_restrictions = [
          "permit_mynetworks"
          "permit_sasl_authenticated"
          "reject_invalid_helo_hostname"
          "reject_non_fqdn_helo_hostname"
        ];
        smtpd_tls_auth_only = true;

        smtpd_tls_chain_files = [
          mailTlsKeyPath
          mailTlsFullchainPath
        ];
        smtpd_tls_security_level = "may";
        smtpd_tls_protocols = ">=TLSv1.2";
        smtpd_tls_mandatory_protocols = ">=TLSv1.2";
        smtpd_tls_ciphers = "high";
        smtpd_tls_mandatory_ciphers = "high";

        tls_high_cipherlist = postfixTls12CipherList;
        tls_preempt_cipherlist = true;
        tls_eecdh_auto_curves = "X25519:prime256v1:secp384r1";

        smtp_dns_support_level = "dnssec";
        smtp_tls_security_level = "dane";
        smtp_tls_protocols = ">=TLSv1.2";
        smtp_tls_mandatory_protocols = ">=TLSv1.2";
        smtp_tls_ciphers = "high";
        smtp_tls_mandatory_ciphers = "high";
      };

      submissionOptions = commonSubmissionOptions;
      submissionsOptions = commonSubmissionOptions;
    };

    # rspamd reads its nameservers from /etc/resolv.conf once, at startup. The
    # stock unit only orders against network.target, which is reached before
    # dhcpcd has processed the router advertisement and written resolv.conf.
    # rspamd then starts with no usable resolver and performs zero DNS lookups
    # for the rest of the boot, silently disabling every RBL, SPF, DKIM, URIBL
    # and hostname check it has. Wait for the resolver to be populated instead.
    systemd.services.rspamd = {
      wants = [
        "network-online.target"
        mailRuntimeConfigUnit
        "redis-rspamd.service"
      ];
      requires = [ mailRuntimeConfigUnit ];
      after = [
        "network-online.target"
        "dhcpcd.service"
        mailRuntimeConfigUnit
        "redis-rspamd.service"
      ];
      environment.CATCHALL_PUBLISHED_LOCALPARTS_FILE = publishedLocalpartsFile;
    };

    # Rspamd 4.3 defaults classifier bayes and the fuzzy worker to Redis; without
    # a local Redis they log classifier/redis errors for every message.
    services.redis.servers.rspamd = {
      enable = true;
      bind = "127.0.0.1";
      port = 6379;
    };

    services.rspamd = {
      enable = true;
      postfix = {
        enable = true;
        config = {
          smtpd_milters = [ "unix:/run/rspamd/rspamd-milter.sock" ];
          non_smtpd_milters = [ "unix:/run/rspamd/rspamd-milter.sock" ];
          # Fail closed: with the previous "accept", a rspamd crash or milter
          # timeout delivered every message unscanned. "tempfail" defers
          # instead, so the sender retries and nothing is lost.
          milter_default_action = "tempfail";
          milter_protocol = "6";
        };
      };
      localLuaRules = ./rules/catchall-rcpt.lua;
      locals."dkim_signing.conf".text = ''
        enabled = true;
        sign_authenticated = true;
        sign_local = true;
        allow_username_mismatch = true;

        selector = "mail";
        path = "/var/dkim/mail.key";
      '';

      locals."dmarc.conf".text = ''
        enabled = true;
        reporting {
          enabled = true;
        }
        actions = {
          reject = "reject";
          quarantine = "add_header";
        };
      '';

      locals."force_actions.conf".text = ''
        rules {
          DMARC_REJECT {
            action = "reject";
            expression = "DMARC_POLICY_REJECT";
            message = "Message rejected per DMARC policy for %s (reject)";
          }
          SPF_FAIL {
            action = "add_header";
            expression = "R_SPF_FAIL";
            message = "SPF validation failed for %s";
          }
        }
      '';

      locals."spf.conf".text = ''
        spf_cache_size = 2k;
      '';

      locals."redis.conf".text = ''
        servers = "127.0.0.1:6379";
      '';

      # URIBL blocks queries from our resolvers with 127.0.0.1, and DNSWL's
      # wildcard responses trip Rspamd's health monitor with false warnings.
      locals."rbl.conf".text = ''
        rbls {
          dnswl {
            disable_monitoring = true;
          }
          dnswl_dwl {
            disable_monitoring = true;
          }
          URIBL_MULTI {
            disabled = true;
          }
        }
      '';

      locals."milter_headers.conf".text = ''
        use = ["authentication-results"];
      '';
    };

    services.dovecot2 = {
      enable = true;
      package = pkgs.dovecot;
      enablePAM = lib.mkForce false;

      settings = {
        dovecot_config_version = config.services.dovecot2.package.version;
        dovecot_storage_version = config.services.dovecot2.package.version;
        # Trash-first arrival: the global Sieve script files every LMTP
        # delivery into Trash before the classifier runs. It only picks a
        # mailbox, so it cannot bounce, relay or auto-reply.
        sieve_extensions = lib.mkIf cfg.trashFirst { fileinto = true; };
        sieve_global_extensions = lib.mkIf cfg.trashFirst { fileinto = true; };
        # Dovecot 2.4 pigeonhole: global Sieve scripts are configured as
        # named sieve_script storages. This one runs after the user script
        # (which nobody uses here) and files every LMTP delivery into Trash.
        "sieve_script trash" = lib.mkIf cfg.trashFirst {
          sieve_script_storage = "trash";
          sieve_script_type = "after";
          sieve_script_driver = "file";
          sieve_script_path = toString (trashFirstSieveScript + "/trash-first.sieve");
          sieve_script_bin_path = trashFirstSieveBinDir;
        };

        protocols = {
          imap = true;
          lmtp = true;
        };

        auth_mechanisms = [
          "plain"
          "login"
        ];

        mail_uid = "virtualMail";
        mail_gid = "virtualMail";
        mail_driver = "maildir";
        mail_path = "~/mail";
        mail_home = "/var/vmail/%{user | domain}/%{user | username}";
        mail_access_groups = "virtualMail";
        mail_plugins.acl = true;
        mailbox_list_layout = "Maildir++";
        mail_shared_explicit_inbox = cfg.sharedExplicitInbox;
        acl_defaults_from_inbox = cfg.sharedInheritInboxAcl;
        acl_driver = "vfile";

        "acl_sharing_map"."dict file".path = "/var/lib/dovecot/db/shared-mailboxes.db";

        "namespace inbox" = {
          inbox = true;
          separator = "/";
          "mailbox \"Archive\"" = {
            auto = "subscribe";
          };
          "mailbox \"Drafts\"" = {
            auto = "subscribe";
            special_use = "\\Drafts";
          };
          "mailbox \"Junk\"" = {
            auto = "subscribe";
            special_use = "\\Junk";
          };
          "mailbox \"Sent\"" = {
            auto = "subscribe";
            special_use = "\\Sent";
          };
          "mailbox \"Trash\"" = {
            auto = "subscribe";
            special_use = "\\Trash";
          };
        };

        "namespace shared" = {
          type = "shared";
          separator = "/";
          prefix = "${cfg.sharedNamespacePrefix}/"
            + lib.optionalString cfg.sharedNamespaceIncludeDomain "$domain/"
            + "$username/";
          list = "children";
          subscriptions = false;
          mail_driver = "maildir";
          mail_path = "/var/vmail/%{owner_user | domain}/%{owner_user | username}/mail";
          mail_index_private_path = "~/mail/${cfg.sharedNamespacePrefix}/%{owner_user}";
        };

        "passdb sops-file" = {
          driver = "passwd-file";
          passwd_file_path = "${dovecotRuntimeDir}/passwd";
        };

        "userdb sops-file" = {
          driver = "passwd-file";
          passwd_file_path = "${dovecotRuntimeDir}/passwd";
          fields = {
            "home:default" = "/var/vmail/%{user | domain}/%{user | username}";
            "uid:default" = "virtualMail";
            "gid:default" = "virtualMail";
          };
        };

        "service auth"."unix_listener auth" = {
          user = "postfix";
          group = "postfix";
          mode = "0660";
        };

        "service lmtp"."unix_listener dovecot-lmtp" = {
          user = "postfix";
          group = "postfix";
          mode = "0600";
        };

        "service imap-login" = {
          "inet_listener imap".port = 143;
          "inet_listener imaps" = {
            port = 993;
            ssl = true;
          };
        };

        "protocol imap".mail_plugins.imap_acl = true;
        "protocol lmtp".mail_plugins = lib.mkIf cfg.trashFirst { sieve = true; };

        ssl = "required";
        ssl_server_cert_file = mailTlsFullchainPath;
        ssl_server_key_file = mailTlsKeyPath;
        ssl_min_protocol = "TLSv1.2";
      };
    };

    environment.systemPackages = lib.mkIf cfg.trashFirst [
      pkgs.dovecot_pigeonhole
    ];


    networking.firewall.allowedTCPPorts = [
      25
      143
      465
      587
      993
    ];
  };
}
