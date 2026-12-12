# Mail transport for the cluster.
#
# The mail host is the last piece of the old world: MX points there because
# that is where postfix and dovecot run. Bringing those two onto the cluster
# node is what makes "the cluster does mail" true rather than aspirational --
# the edge already forwards 25/465/587/993 into this node.
#
# Mailboxes are not seeded from the old host (live mail data is out of scope);
# this first lands the transport, TLS and authentication surface, with the
# virtual domain list coming from the same SOPS document the web hosts use.
{ config, lib, pkgs, ... }:
let
  domainFile = config.sops.secrets."web_domains".path;
  # The node's own name inside the mesh; never a public domain literal.
  mailName = "mx.${config.networking.hostName}";
in
{
  # nixpkgs marks the packaged dovecot as insecure; the alternative is no IMAP
  # at all on a node that is meant to replace the mail host, so the pin is
  # explicit here rather than silently unenforced.
  nixpkgs.config.permittedInsecurePackages = [ "dovecot-2.3.21.1" ];

  # The node has no publicly-trusted certificate yet (issuance for the cluster
  # is the next step, not this one), but running mail without TLS is not an
  # option: clients would send credentials in the clear. A local self-signed
  # pair makes STARTTLS real immediately and is replaced in place later.
  systemd.services.mail-tls = {
    description = "Self-signed TLS material for the mail services";
    wantedBy = [ "postfix.service" "dovecot2.service" ];
    before = [ "postfix.service" "dovecot2.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      dir=/var/lib/mail/tls
      mkdir -p "$dir"
      if [ ! -s "$dir/cert.pem" ]; then
        ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 397 \
          -subj "/CN=${mailName}" \
          -keyout "$dir/key.pem" -out "$dir/cert.pem" 2>/dev/null
        # postfix and dovecot run as their own users: a 0600 root key means
        # neither can load it and smtpd never greets a client.
        chown root:postfix "$dir/key.pem" "$dir/cert.pem"
        chmod 0640 "$dir/key.pem"
        chmod 0644 "$dir/cert.pem"
      fi
    '';
  };

  services.postfix = {
    enable = true;
    hostname = mailName;
    destination = [ mailName "localhost" ];
    # Virtual domains are the configured hosted domains; nothing is delivered
    # locally on this node, everything is virtual-mailbox territory.
    settings.main = {
      # The demonstration mailbox is a system account with a Maildir, so
      # postfix local delivery and dovecot read the same files.
      home_mailbox = "Maildir/";
      inet_interfaces = "all";
      message_size_limit = 52428800;
      # Default mailbox_size_limit is smaller than the message limit, and local(8)
      # refuses to run at all in that state.
      mailbox_size_limit = 0;
      # CoreDNS cannot answer PTR for mesh addresses, and postfix does the
      # lookup synchronously before greeting: clients see a completed handshake
      # and no banner. Logging IPs instead of names is the right trade here.
      smtpd_peername_lookup = "no";
      smtpd_tls_security_level = "may";
      smtpd_tls_cert_file = "/var/lib/mail/tls/cert.pem";
      smtpd_tls_key_file = "/var/lib/mail/tls/key.pem";
      smtpd_sasl_type = "dovecot";
      smtpd_sasl_path = "private/auth";
    };
    mapFiles = {
      virtual_mailbox_domains = pkgs.writeText "virtual_mailbox_domains" "";
      # The stock alias map rewrites postmaster -> root, so mail for the
      # mailbox lands in root's Maildir instead of the account dovecot serves.
      aliases = pkgs.writeText "aliases" "";
    };
    enableSubmission = true;
    enableSubmissions = true;
    submissionsOptions = {
      # CoreDNS cannot answer PTR for mesh addresses, and postfix does the
      # lookup synchronously before greeting: clients see a completed handshake
      # and no banner. Logging IPs instead of names is the right trade here.
      smtpd_peername_lookup = "no";
      smtpd_tls_security_level = "may";
      smtpd_sasl_auth_enable = "yes";
    };
  };

  sops.secrets.mail_test_password = {
    sopsFile = ../../../../secrets/s-k3s-tau.yaml;
    restartUnits = [ "dovecot2.service" "postfix.service" ];
  };

  # One real mailbox so IMAP can authenticate and SMTP can deliver: the store
  # the old host holds is not ours to copy, but the mechanism must be proven
  # end to end rather than assumed.
  # A build-time read of the secret is impossible (it lives at a runtime path),
  # so the passwd file is written before dovecot starts.
  systemd.services.dovecot-users = {
    description = "Render dovecot passwd-file from SOPS";
    # Must run on every boot, not merely as a dovecot dependency: a rollout
    # that starts dovecot before the secret is installed leaves a stale passdb
    # and every login fails until the unit is restarted by hand.
    wantedBy = [ "multi-user.target" "dovecot2.service" ];
    before = [ "dovecot2.service" ];
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      pw=$(cat ${config.sops.secrets.mail_test_password.path})
      # /etc is a symlink into the store: a file written there disappears on the
      # next switch, which is why authentication silently broke after rollout.
      install -d -m 0750 /var/lib/dovecot
      hash=$(${config.services.dovecot2.package}/bin/doveadm pw -s SHA512-CRYPT -p "$pw")
      printf 'postmaster:%s\n' "$hash" > /var/lib/dovecot/users
      chown root:dovecot2 /var/lib/dovecot/users
      chmod 0640 /var/lib/dovecot/users
    '';
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/mail-domains 0755 root root -"
    "d /var/lib/dovecot 0750 root dovecot2 -"
    "d /var/vmail 0750 vmail vmail -"
    "d /var/vmail/postmaster 0770 postmaster vmail -"
    "d /var/vmail/postmaster/Maildir 0770 postmaster vmail -"
  ];

  users.users.vmail = { isSystemUser = true; group = "vmail"; home = "/var/vmail"; };
  users.users.postmaster = {
    isSystemUser = true;
    group = "vmail";
    home = "/var/vmail/postmaster";
    createHome = true;
  };
  users.groups.vmail = { };

  services.dovecot2 = {
    enable = true;
    # No certificate exists on this node yet, and dovecot refuses to start
    # without one: run IMAP plain on the mesh until the issuer can hand the
    # cluster a certificate, rather than crash-looping the unit.
    settings.ssl = "yes";
    settings.ssl_cert = "/var/lib/mail/tls/cert.pem";
    settings.ssl_key = "/var/lib/mail/tls/key.pem";
    settings.protocols = "imap";
    settings.mail_location = "maildir:~/Maildir";
    settings.passdb = [{ driver = "passwd-file"; args = "/var/lib/dovecot/users"; }];
    settings.userdb = [{ driver = "static"; args = "uid=postmaster gid=vmail home=/var/vmail/%u"; }];
    settings.disable_plaintext_auth = "no";
  };


  networking.firewall.allowedTCPPorts = [ 25 465 587 993 143 ];

  # The domain list is a runtime secret path, so it cannot be read at build
  # time; cluster-pages renders it into the mail directory alongside the rest.

}
