# Mail as a first-class k3s workload.
#
# The workload runs as a single-replica Deployment with its maildirs, Postfix
# queue and Dovecot ACL database on one Longhorn PVC. A K3s LoadBalancer Service
# (ServiceLB/Klipper) exposes the raw mail ports through an ingress-node pool;
# failover is Kubernetes rescheduling the pod and updating the Service
# endpoints, not a hand-maintained list of control-plane addresses.
#
# The image is built from the same NixOS mail module as the old host service,
# so the rendered Postfix/Dovecot configuration and mailbox rendering script are
# identical. Both workload-capable k3s servers import this module: either can
# render the manifest and preload the identical image, and whichever node the
# pod lands on has the decrypted SOPS mailbox files under /run/secrets.
{ config
, lib
, name
, pkgs
, profiles
, relativeRepo
, self
, ...
}:
let
  hostName = config.networking.hostName;
  etcdCluster = config.local.k3s.etcdCluster;
  clusterBuildHost = {
    preprod = "s-k3s-tau";
    prod = "s-k3s-tau-prod";
  }.${etcdCluster};
  relayHost = {
    preprod = "100.66.0.40";
    prod = "100.67.0.40";
  }.${etcdCluster};
  isProdMail = etcdCluster == "prod";
  mailSopsFile =
    if isProdMail then
      relativeRepo.sourcePath "secrets/k3s-mail-prod.yaml"
    else
      relativeRepo.sourcePath "secrets/k3s-mail.yaml";
  mailboxSetNames =
    if isProdMail then
      profiles.mail.inventory.edgeMailboxSets
    else
      profiles.mail.inventory.clusterMailboxSets;
  mailAccountNames =
    if isProdMail then
      profiles.mail.inventory.hostedMailAccounts
    else
      [
        "mail-account-001"
        "mail-account-002"
        "mail-account-003"
        "mail-account-004"
      ];
  postfixPkg = config.services.postfix.package;
  dovecotPkg = config.services.dovecot2.package;

  postfixSetup = pkgs.writeText "k3s-mail-postfix-setup.sh" config.systemd.services.postfix-setup.script;
  renderRuntime = config.systemd.services."${hostName}-mail-runtime-config".script;
  dovecotConf = toString config.environment.etc."dovecot/dovecot.conf".source;
  nsswitchConf = toString config.environment.etc."nsswitch.conf".source;
  servicesEtc = toString config.environment.etc.services.source;

  # Same static NixOS security-wrapper trick used for /run/wrappers/bin. Nix
  # store outputs cannot carry setgid bits, so the entrypoint installs these
  # into the writable container layer at startup with owner root:postdrop and
  # mode 2511.
  unsecvars = lib.overrideDerivation (pkgs.srcOnly pkgs.glibc) ({ name, ... }: {
    name = "${name}-unsecvars";
    installPhase = ''
      mkdir $out
      cp sysdeps/generic/unsecvars.h $out
    '';
  });
  mkWrapper = sourceProg: pkgs.pkgsStatic.callPackage "${pkgs.path}/nixos/modules/security/wrappers/wrapper.nix" {
    inherit sourceProg unsecvars;
  };
  wrapperSendmail = mkWrapper "${postfixPkg}/bin/sendmail";
  wrapperPostdrop = mkWrapper "${postfixPkg}/bin/postdrop";

  binPath = lib.makeBinPath [
    pkgs.coreutils
    pkgs.findutils
    pkgs.gnugrep
    pkgs.gnused
    pkgs.gawk
    pkgs.procps
    pkgs.postfix
    pkgs.dovecot
    pkgs.python3
    pkgs.openssl
    pkgs.shadow
    pkgs.util-linux
    pkgs.gnutar
    pkgs.gzip
    pkgs.acl
    pkgs.attr
    pkgs.rspamd
  ];

  virtualMailUid = 993;

  entrypoint = pkgs.writeScript "k3s-mail-entrypoint" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${binPath}
    export HOME=/root

    # doveadm/dovecot write temporary config files under /tmp; the image root
    # has no writable /tmp unless we create it in the container layer.
    install -d -m 1777 /tmp
    install -d -m 0755 /run/wrappers/bin /run/dovecot2 /run/mail /run/mail/mail
    install -d -m 0750 -o root -g postfix /run/mail/mail/postfix
    install -d -m 0750 -o root -g dovecot2 /run/mail/mail/dovecot
    install -d -m 0755 -o root -g root /run/current-system/sw/lib/dovecot
    ln -sfn ${dovecotPkg}/lib/dovecot/modules /run/current-system/sw/lib/dovecot/modules

    install -m 2511 -o root -g 14 /usr/libexec/mail-wrappers/sendmail /run/wrappers/bin/sendmail
    install -m 2511 -o root -g 14 /usr/libexec/mail-wrappers/postdrop /run/wrappers/bin/postdrop

    install -d -m 0750 -o virtualMail -g virtualMail /var/vmail
    install -d -m 0755 -o root -g root /var/lib/postfix /var/lib/dovecot /var/lib/mail
    install -d -m 0700 -o postfix -g postfix /var/lib/postfix/data
    install -d -m 0770 -o virtualMail -g virtualMail /var/lib/dovecot/db
    install -d -m 0755 -o root -g root /var/lib/mail/tls
    install -d -m 0755 -o root -g root /var/dkim
    install -d -m 0755 -o rspamd -g rspamd /run/rspamd
    install -d -m 0700 -o rspamd -g rspamd /var/lib/rspamd

    # DKIM material comes from the migrated mail state; preprod/testing may
    # generate a persistent test key, but the production workload must never
    # silently invent a replacement that no DNS record publishes.
    if [ ! -s /var/dkim/mail.key ]; then
      for key in /var/dkim/*.mail.key; do
        [ -e "$key" ] || continue
        cp -a "$key" /var/dkim/mail.key
        break
      done
    fi
    if [ ! -s /var/dkim/mail.key ]; then
      if [ ${if isProdMail then "0" else "1"} -eq 1 ]; then
        ${pkgs.openssl}/bin/openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 \
          -out /var/dkim/mail.key 2>/dev/null
      else
        echo "rspamd: no migrated DKIM key in /var/dkim/mail.key" >&2
        exit 1
      fi
    fi
    chown rspamd:rspamd /var/dkim/mail.key
    chmod 0400 /var/dkim/mail.key

    if [ ! -s /var/lib/mail/tls/cert.pem ] || [ ! -s /var/lib/mail/tls/key.pem ]; then
      ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 397 \
        -subj "/CN=${hostName}" \
        -keyout /var/lib/mail/tls/key.pem -out /var/lib/mail/tls/cert.pem 2>/dev/null
    fi
    chown root:postfix /var/lib/mail/tls/cert.pem /var/lib/mail/tls/key.pem
    chmod 0644 /var/lib/mail/tls/cert.pem
    chmod 0640 /var/lib/mail/tls/key.pem

    ${pkgs.bash}/bin/bash /usr/local/bin/postfix-setup.sh
    ${renderRuntime}

    ${dovecotPkg}/bin/dovecot -F &
    dovecot_pid=$!
    for _ in $(seq 1 60); do
      if [ -S /run/dovecot2/auth ] && [ -S /run/dovecot2/dovecot-lmtp ]; then
        break
      fi
      if ! kill -0 "$dovecot_pid" 2>/dev/null; then
        echo "dovecot exited before sockets were ready" >&2
        wait "$dovecot_pid" || true
        exit 1
      fi
      sleep 1
    done
    if [ ! -S /run/dovecot2/auth ] || [ ! -S /run/dovecot2/dovecot-lmtp ]; then
      echo "dovecot sockets did not appear" >&2
      kill "$dovecot_pid" 2>/dev/null || true
      exit 1
    fi

    ${pkgs.util-linux}/bin/setpriv --reuid=rspamd --regid=rspamd --groups=13 -- \
      ${pkgs.rspamd}/bin/rspamd -c /etc/rspamd/rspamd.conf -f &
    rspamd_pid=$!
    for _ in $(seq 1 60); do
      if [ -S /run/rspamd/rspamd-milter.sock ]; then
        break
      fi
      if ! kill -0 "$rspamd_pid" 2>/dev/null; then
        echo "rspamd exited before the milter socket was ready" >&2
        wait "$rspamd_pid" || true
        kill "$dovecot_pid" 2>/dev/null || true
        exit 1
      fi
      sleep 1
    done
    if [ ! -S /run/rspamd/rspamd-milter.sock ]; then
      echo "rspamd milter socket did not appear" >&2
      kill "$rspamd_pid" "$dovecot_pid" 2>/dev/null || true
      exit 1
    fi

    ${postfixPkg}/bin/postfix start
    master_pid_file=/var/lib/postfix/queue/pid/master.pid
    for _ in $(seq 1 30); do
      if [ -s "$master_pid_file" ]; then
        break
      fi
      sleep 1
    done
    if [ ! -s "$master_pid_file" ]; then
      echo "postfix master pid file did not appear" >&2
      ${postfixPkg}/bin/postfix stop || true
      kill "$rspamd_pid" "$dovecot_pid" 2>/dev/null || true
      exit 1
    fi

    cleanup() {
      ${postfixPkg}/bin/postfix stop >/dev/null 2>&1 || true
      kill "$rspamd_pid" "$dovecot_pid" 2>/dev/null || true
      wait "$rspamd_pid" 2>/dev/null || true
      wait "$dovecot_pid" 2>/dev/null || true
      exit 0
    }
    trap cleanup TERM INT

    while true; do
      if ! kill -0 "$dovecot_pid" 2>/dev/null; then
        echo "dovecot exited" >&2
        ${postfixPkg}/bin/postfix stop >/dev/null 2>&1 || true
        kill "$rspamd_pid" 2>/dev/null || true
        exit 1
      fi
      if ! kill -0 "$rspamd_pid" 2>/dev/null; then
        echo "rspamd exited" >&2
        ${postfixPkg}/bin/postfix stop >/dev/null 2>&1 || true
        kill "$dovecot_pid" 2>/dev/null || true
        exit 1
      fi
      if [ -r "$master_pid_file" ]; then
        master_pid=$(cat "$master_pid_file" 2>/dev/null || true)
        if [ -n "$master_pid" ] && ! kill -0 "$master_pid" 2>/dev/null; then
          echo "postfix master exited" >&2
          kill "$rspamd_pid" "$dovecot_pid" 2>/dev/null || true
          exit 1
        fi
      fi
      sleep 5 &
      wait $! || true
    done
  '';

  rootfs = pkgs.runCommand "k3s-mail-rootfs" { } ''
    mkdir -p $out/etc/dovecot $out/usr/local/bin \
      $out/usr/libexec/mail-wrappers $out/bin $out/var/empty $out/root
    ln -s ${pkgs.bash}/bin/bash $out/bin/sh
    ln -s ${pkgs.coreutils}/bin/false $out/bin/false
    ln -s /var/lib/postfix/conf $out/etc/postfix
    ln -s ${dovecotConf} $out/etc/dovecot/dovecot.conf
    ln -s ${nsswitchConf} $out/etc/nsswitch.conf
    ln -s ${servicesEtc} $out/etc/services
    ln -s ${config.environment.etc.rspamd.source} $out/etc/rspamd

    cat > $out/etc/passwd <<'EOF'
    root:x:0:0:root:/root:/bin/sh
    postfix:x:13:13:Postfix mail server user:/var/empty:/bin/false
    rspamd:x:${toString config.ids.uids.rspamd}:${toString config.ids.gids.rspamd}:rspamd:/var/empty:/bin/false
    dovecot2:x:46:46:Dovecot user:/var/empty:/bin/false
    dovenull:x:47:47:Dovecot user for untrusted logins:/var/empty:/bin/false
    virtualMail:x:${toString virtualMailUid}:${toString virtualMailUid}:Virtual Mail User:/var/vmail:/bin/false
    nobody:x:65534:65534:Unprivileged account:/var/empty:/bin/false
    EOF
    cat > $out/etc/group <<'EOF'
    root:x:0:
    postfix:x:13:
    postdrop:x:14:
    rspamd:x:${toString config.ids.gids.rspamd}:
    dovecot2:x:46:
    dovenull:x:47:
    virtualMail:x:${toString virtualMailUid}:
    nogroup:x:65534:
    nobody:x:65534:
    EOF

    cp ${entrypoint} $out/entrypoint.sh
    chmod 0755 $out/entrypoint.sh
    cp ${postfixSetup} $out/usr/local/bin/postfix-setup.sh
    chmod 0755 $out/usr/local/bin/postfix-setup.sh
    cp ${wrapperSendmail}/bin/security-wrapper $out/usr/libexec/mail-wrappers/sendmail
    cp ${wrapperPostdrop}/bin/security-wrapper $out/usr/libexec/mail-wrappers/postdrop
    chmod 0755 $out/usr/libexec/mail-wrappers/sendmail $out/usr/libexec/mail-wrappers/postdrop
  '';

  # Content-addressed tag: the image is imported asynchronously by k3s at
  # boot, so a mutable :local tag lets the kubelet start a stale cached image
  # (IfNotPresent) and never notice the new import. A tag derived from the
  # rootfs derivation changes whenever the entrypoint, config or packages do.
  imageTag = builtins.substring 0 16 (builtins.hashString "sha256" rootfs.drvPath);

  mailImage = pkgs.dockerTools.buildLayeredImage {
    name = "k3s-mail";
    tag = imageTag;
    contents = [ rootfs ];
    config = {
      Entrypoint = [ "/entrypoint.sh" ];
      Cmd = [ ];
      Env = [
        "PATH=${binPath}"
        "HOME=/root"
      ];
      WorkingDir = "/";
    };
  };

  # One PVC, mounted at the few absolute paths the shared mail module and
  # Postfix/Dovecot compile in. subPath keeps the directories disjoint.
  mailDataMounts = [
    {
      name = "mail-data";
      mountPath = "/var/vmail";
      subPath = "vmail";
    }
    {
      name = "mail-data";
      mountPath = "/var/lib/postfix";
      subPath = "postfix";
    }
    {
      name = "mail-data";
      mountPath = "/var/lib/dovecot";
      subPath = "dovecot";
    }
    {
      name = "mail-data";
      mountPath = "/var/lib/mail";
      subPath = "mail";
    }
    {
      name = "mail-data";
      mountPath = "/var/dkim";
      subPath = "dkim";
    }
  ];

  manifestsFor = imageRef: [
    {
      apiVersion = "v1";
      kind = "Namespace";
      metadata.name = "mail";
    }
    {
      apiVersion = "v1";
      kind = "PersistentVolumeClaim";
      metadata = {
        name = "mail-data";
        namespace = "mail";
      };
      spec = {
        accessModes = [ "ReadWriteOnce" ];
        storageClassName = "longhorn";
        resources.requests.storage = "1Gi";
      };
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = {
        name = "mail";
        namespace = "mail";
      };
      spec = {
        replicas = 1;
        strategy.type = "Recreate";
        selector.matchLabels.app = "mail";
        template = {
          metadata.labels.app = "mail";
          spec = {
            terminationGracePeriodSeconds = 30;
            tolerations = [
              {
                key = "node.kubernetes.io/not-ready";
                operator = "Exists";
                effect = "NoExecute";
                tolerationSeconds = 30;
              }
              {
                key = "node.kubernetes.io/unreachable";
                operator = "Exists";
                effect = "NoExecute";
                tolerationSeconds = 30;
              }
            ];
            containers = [
              {
                name = "mail";
                image = imageRef;
                imagePullPolicy = "IfNotPresent";
                ports = [
                  { name = "smtp"; containerPort = 25; protocol = "TCP"; }
                  { name = "submission"; containerPort = 587; protocol = "TCP"; }
                  { name = "imap"; containerPort = 143; protocol = "TCP"; }
                ];
                securityContext = {
                  runAsUser = 0;
                  allowPrivilegeEscalation = true;
                  capabilities.add = [
                    "CHOWN"
                    "DAC_OVERRIDE"
                    "FOWNER"
                    "NET_BIND_SERVICE"
                    "SETGID"
                    "SETUID"
                    "SYS_CHROOT"
                    "SYS_RESOURCE"
                  ];
                };
                readinessProbe = {
                  tcpSocket.port = 25;
                  initialDelaySeconds = 2;
                  periodSeconds = 5;
                  failureThreshold = 12;
                };
                livenessProbe = {
                  tcpSocket.port = 143;
                  initialDelaySeconds = 15;
                  periodSeconds = 10;
                  failureThreshold = 6;
                };
                volumeMounts = mailDataMounts ++ [
                  {
                    name = "secrets";
                    mountPath = "/run/secrets";
                    readOnly = true;
                  }
                ];
                resources = {
                  requests = { cpu = "50m"; memory = "128Mi"; };
                  limits = { memory = "512Mi"; };
                };
              }
            ];
            volumes = [
              {
                name = "mail-data";
                persistentVolumeClaim.claimName = "mail-data";
              }
              {
                name = "secrets";
                hostPath = {
                  path = "/run/secrets";
                  type = "Directory";
                };
              }
            ];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = {
        name = "mail";
        namespace = "mail";
        annotations = {
          # s-delta is tainted ingress-only; ServiceLB copies this into the
          # svclb pod tolerations. Without it the LoadBalancer pod cannot
          # schedule on s-delta and no hostPort is opened on the public edge.
          "svccontroller.k3s.cattle.io/tolerations" = builtins.toJSON [
            {
              key = "ingress";
              operator = "Exists";
              effect = "NoSchedule";
            }
          ];
        };
      };
      spec = {
        type = "LoadBalancer";
        externalTrafficPolicy = "Cluster";
        selector.app = "mail";
        ports = [
          { name = "smtp"; port = 25; targetPort = 25; protocol = "TCP"; }
          { name = "submission"; port = 587; targetPort = 587; protocol = "TCP"; }
          { name = "imap"; port = 143; targetPort = 143; protocol = "TCP"; }
        ];
      };
    }
  ];
in
{
  imports = [
    profiles.nixos.mail.server
    profiles.nixos.mail.mailbox-sets
  ];

  options.local.k3sMail = {
    image = lib.mkOption {
      type = lib.types.package;
      description = "The k3s mail workload image loaded by both control-plane servers.";
    };
    tag = lib.mkOption {
      type = lib.types.str;
      description = "Content-addressed image tag shared by both control-plane servers.";
    };
  };

  config = lib.mkMerge [
    # Each cluster builds its image once on its canonical tau server; the other
    # server loads that exact derivation instead of rebuilding a second
    # (possibly hostname-different) image under the same tag.
    (lib.mkIf (name == clusterBuildHost) {
      local.k3sMail.image = mailImage;
      local.k3sMail.tag = imageTag;
    })
    (lib.mkIf (name != clusterBuildHost) {
      local.k3sMail.image = self.nixosConfigurations.${clusterBuildHost}.config.local.k3sMail.image;
      local.k3sMail.tag = self.nixosConfigurations.${clusterBuildHost}.config.local.k3sMail.tag;
    })
    {
      local.mail.mailboxSets = {
        enable = true;
        names = mailboxSetNames;
        accountNames = mailAccountNames;
      };

      profiles.mail.server = {
        enable = true;
        sopsFile = mailSopsFile;
        runtimeRoot = "/run/mail";
        sharedNamespacePrefix = "s";
        sharedNamespaceIncludeDomain = false;
        sharedExplicitInbox = false;
        sharedInheritInboxAcl = true;
        sharedSubscriptions = {
          service.wantedBy = lib.mkForce [ ];
          service.startWithDovecot = lib.mkForce false;
          timer.enable = false;
        };
        networkAddress.unit = "network-online.target";
        networkAddress.secretName = "mail/network/env";
        tls = {
          fullchainPath = "/var/lib/mail/tls/cert.pem";
          keyPath = "/var/lib/mail/tls/key.pem";
        };
        retention.enable = false;
        daneTlsaCheck.enable = false;
        # The pod relays via s-gamma over its Nebula overlay, so it must not
        # try to bind a node's public address (the pod moves between tau and
        # sigma).
        outboundPublicBind = false;
        domainLocalCatchall = true;
      };

      # Pin the virtual mailbox uid to the value the existing /persist maildir
      # owner has; the image bakes the same numeric uid into /etc/passwd.
      users.users.virtualMail.uid = lib.mkForce virtualMailUid;
      users.groups.virtualMail.gid = lib.mkForce virtualMailUid;

      sops.secrets."mail/network/env" = {
        sopsFile = mailSopsFile;
        restartUnits = [ ];
      };

      # Config files are still generated by the NixOS mail modules for the
      # container image, but the host must not run a second Postfix/Dovecot.
      # Keep services.rspamd.enable on so /etc/rspamd is generated for the
      # image, then switch off the host unit itself.
      services.rspamd.enable = lib.mkForce true;
      systemd.services.rspamd.enable = lib.mkForce false;
      systemd.services.postfix.enable = lib.mkForce false;
      systemd.services.postfix-setup.enable = lib.mkForce false;
      systemd.services.dovecot.enable = lib.mkForce false;
      systemd.services."${hostName}-mail-runtime-config".enable = lib.mkForce false;
      systemd.services."${hostName}-mail-shared-subscriptions".enable = lib.mkForce false;

      # The edge relay (s-gamma) reaches this pod from its overlay node IP;
      # local hosted-domain mail delivered through that relay needs
      # permit_mynetworks to pass the sender-domain guard. External ServiceLB
      # traffic arrives from the svclb pod, never from the relay node.
      services.postfix.settings.main.mynetworks = lib.mkForce [
        "127.0.0.0/8"
        "10.42.2.0/32"
      ];
      services.postfix.settings.main.smtpd_peername_lookup = lib.mkForce "no";
      services.postfix.settings.main.smtpd_milters = lib.mkForce [ "unix:/run/rspamd/rspamd-milter.sock" ];
      services.postfix.settings.main.non_smtpd_milters = lib.mkForce [ "unix:/run/rspamd/rspamd-milter.sock" ];
      services.postfix.settings.main.milter_default_action = lib.mkForce "tempfail";
      services.postfix.settings.main.smtpd_tls_auth_only = lib.mkForce false;
      services.postfix.settings.main.relayhost = lib.mkForce [ "[${relayHost}]:2525" ];
      services.postfix.settings.main.smtp_fallback_relay = lib.mkForce "";
      services.postfix.settings.main.inet_protocols = lib.mkForce "ipv4";
      services.postfix.submissionOptions.smtpd_tls_security_level = lib.mkForce "none";

      # Outbound SMTP can only reach the s-gamma relay on this cluster's
      # overlay. Direct internet delivery and any fallback to s-delta are
      # rejected at the host firewall, so a relay outage leaves mail queued.
      networking.firewall.extraCommands = lib.mkAfter ''
        set -eu
        relay=${relayHost}
        lock4() {
          chain=$1
          iptables -N MAIL_EGRESS 2>/dev/null || true
          iptables -F MAIL_EGRESS
          iptables -A MAIL_EGRESS -d "$relay" -p tcp -m multiport --dports 25,465,587,2525 -j ACCEPT
          iptables -A MAIL_EGRESS -d 127.0.0.0/8 -p tcp -m multiport --dports 25,465,587,2525 -j ACCEPT
          iptables -A MAIL_EGRESS -p tcp -m multiport --dports 25,465,587,2525 -j REJECT --reject-with tcp-reset
          iptables -C "$chain" -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS 2>/dev/null ||
            iptables -I "$chain" 1 -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS
        }
        lock4 OUTPUT
        lock4 FORWARD
        if command -v ip6tables >/dev/null 2>&1; then
          ip6tables -N MAIL_EGRESS6 2>/dev/null || true
          ip6tables -F MAIL_EGRESS6
          ip6tables -A MAIL_EGRESS6 -d ::1/128 -p tcp -m multiport --dports 25,465,587,2525 -j ACCEPT
          ip6tables -A MAIL_EGRESS6 -p tcp -m multiport --dports 25,465,587,2525 -j REJECT --reject-with tcp-reset
          ip6tables -C OUTPUT -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS6 2>/dev/null ||
            ip6tables -I OUTPUT 1 -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS6
          ip6tables -C FORWARD -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS6 2>/dev/null ||
            ip6tables -I FORWARD 1 -p tcp -m multiport --dports 25,465,587,2525 -j MAIL_EGRESS6
        fi
      '';

      services.dovecot2.settings.auth_allow_cleartext = lib.mkForce true;
      services.dovecot2.settings.ssl = lib.mkForce "no";
      services.dovecot2.settings.mail_plugin_dir = lib.mkForce "${dovecotPkg}/lib/dovecot/modules";

      networking.firewall.allowedTCPPorts = [ 25 465 587 143 993 ];

      services.k3s.images = [ config.local.k3sMail.image ];
      services.k3s.manifests.mail.content = manifestsFor "k3s-mail:${config.local.k3sMail.tag}";

      # The activation-time symlink created by services.k3s.images lands on the
      # ephemeral root filesystem and is then hidden by the persisted
      # /var/lib/rancher bind mount in k3s' preStart. Re-link it after the mount
      # so k3s imports the image into containerd on every boot.
      systemd.services.k3s.preStart = lib.mkAfter ''
        install -d -m 0755 /var/lib/rancher/k3s/agent/images
        ${pkgs.coreutils}/bin/ln -sfn ${config.local.k3sMail.image} \
          /var/lib/rancher/k3s/agent/images/${config.local.k3sMail.image.name}
      '';
    }
  ];
}
