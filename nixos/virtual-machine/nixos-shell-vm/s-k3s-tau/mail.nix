# Mail for the cluster node, configured exactly like the mail host.
#
# The hand-written postfix/dovecot block that used to live here proved the
# transport end to end but served a single SOPS password. The real stack is the
# pair of profiles s-gamma uses: `mail.server` (postfix + dovecot + virtual
# accounts + shared namespaces) and `mail.mailbox-sets`, which is what turns the
# SOPS mailbox YAML into actual accounts.
{ config, lib, pkgs, profiles, relativeRepo, ... }:
{
  imports = [
    profiles.nixos.mail.server
    profiles.nixos.mail.mailbox-sets
  ];

  # The cluster serves the same numbered mailbox sets as the rest of the fleet
  # -- one set per domain it hosts, with accounts 001..004.
  # There is deliberately no cluster-specific copy: a second copy of a mailbox
  # is a second password, and the ad-hoc "cluster"/"k3s-mailbox-b" sets had
  # exactly that, so every client that still used the fleet password failed
  # against this host. Recipients for these files live in .sops.yaml (the
  # mailbox-00[123] and mail-account-00[1-4] rules add the cluster hosts).
  local.mail.mailboxSets = {
    enable = true;
    names = [
      "mailbox-001"
      "mailbox-002"
      "mailbox-003"
    ];
    accountNames = [
      "mail-account-001"
      "mail-account-002"
      "mail-account-003"
      "mail-account-004"
    ];
  };

  profiles.mail.server = {
    enable = true;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    sharedNamespacePrefix = "s";
    sharedNamespaceIncludeDomain = false;
    sharedExplicitInbox = false;
    sharedInheritInboxAcl = true;
    # The manager treats any failed unit as an unhealthy image and reverts the
    # whole VM to the previous generation. This one runs at boot, before
    # dovecot can provide the ACL dict, so it fails every time. It is only a
    # projection refresh -- run it on demand, not at boot.
    sharedSubscriptions = {
      service.wantedBy = lib.mkForce [ ];
      service.startWithDovecot = lib.mkForce false;
      timer.enable = false;
    };
    networkAddress.unit = "network-online.target";
    networkAddress.secretName = "mail/network/env";
    tls = {
      # On /persist: the guest root is rebuilt on every start, and a cert
      # generated there rotates on every reboot (clients that had accepted it
      # see a new unknown CA). Inbound SMTP still offers STARTTLS, so this pair
      # has to survive a restart.
      fullchainPath = "/persist/var/lib/mail/tls/cert.pem";
      keyPath = "/persist/var/lib/mail/tls/key.pem";
    };
    # No server-side expunge/retention on this host.
    retention.enable = false;
  };

  # A self-signed pair until the issuer can hand the cluster a certificate; the
  # delegated _acme-challenge zones make that possible, but nothing drives them
  # yet.
  # The profile points postfix at an rspamd milter. On this host rspamd cannot
  # start (its runtime unit requires a DKIM key that does not exist yet), and a
  # milter that is down rejects *every* message with 451. Until DKIM material is
  # provisioned, postfix must not consult a milter at all.
  # CoreDNS cannot answer PTR for mesh addresses, and smtpd performs the lookup
  # synchronously before the banner: clients complete the handshake and then get
  # nothing. Log addresses instead of names.
  services.postfix.settings.main.smtpd_peername_lookup = lib.mkForce "no";

  # rspamd is not usable here (its runtime-config unit wants DKIM keys that do
  # not exist yet) and a failed unit rejects the whole image, so keep it off.
  services.rspamd.enable = lib.mkForce false;

  services.postfix.settings.main.smtpd_milters = lib.mkForce "";
  services.postfix.settings.main.non_smtpd_milters = lib.mkForce "";

  systemd.services.mail-tls = {
    description = "TLS material for the mail services";
    # Both daemons read this pair; either one starting first fails once and the
    # manager then treats the whole image as unhealthy.
    wantedBy = [ "postfix.service" "dovecot.service" ];
    before = [ "postfix.service" "dovecot.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      dir=/persist/var/lib/mail/tls
      mkdir -p "$dir"
      if [ ! -s "$dir/cert.pem" ]; then
        ${pkgs.openssl}/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 397 \
          -subj "/CN=${config.networking.hostName}" \
          -keyout "$dir/key.pem" -out "$dir/cert.pem" 2>/dev/null
      fi
      chown root:postfix "$dir/cert.pem" "$dir/key.pem"
      chmod 0644 "$dir/cert.pem"
      chmod 0640 "$dir/key.pem"
    '';
  };

  # The profile reads these paths but does not declare them.
  sops.secrets."mail/server/env" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    restartUnits = [ "postfix.service" "dovecot.service" ];
  };
  sops.secrets."mail/network/env" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    restartUnits = [ "postfix.service" "dovecot.service" ];
  };

  # The edge terminates client TLS and hands the connection on inside nebula
  # (already encrypted). Dovecot therefore sees a plaintext hop and refuses the
  # login -- "LOGINDISABLED" in the capability list, which is what made every
  # client fail even with correct credentials. Trust the mesh, not the world.
  # dovecot 2.4 renamed this: `disable_plaintext_auth` is gone and is a fatal
  # config error, which took the whole mail runtime down.
  services.dovecot2.settings.auth_allow_cleartext = lib.mkForce true;


  # Same reason on submission: the edge already did TLS, so AUTH must be
  # allowed on the internal hop.
  services.postfix.settings.main.smtpd_tls_auth_only = lib.mkForce false;
  # Do not offer STARTTLS on the client-facing passthrough ports (143, 587).
  #
  # The edge terminates client TLS on 465/993 with the ingress certificate,
  # which covers every apex and wildcard we serve. The 143/587 listeners are a
  # raw stream proxy, so a client that upgrades with STARTTLS lands on this
  # host's certificate -- self-signed, generated at boot, and therefore a CA
  # failure for every client that validates (the old one rotated whenever the
  # guest rebooted). Inbound SMTP on 25 keeps opportunistic STARTTLS: senders
  # do not validate there, and refusing it would only lose mail.
  services.postfix.submissionOptions.smtpd_tls_security_level = lib.mkForce "none";
  services.dovecot2.settings.ssl = lib.mkForce "no";

  # This projection needs a running dovecot and a populated ACL dict, and it
  # fails on the first boot. A single failed unit makes the VM manager declare
  # the whole image unhealthy and revert it, so keep it out of boot entirely.
  systemd.services."${config.networking.hostName}-mail-shared-subscriptions".enable = lib.mkForce false;

  # Sending over IPv6 is refused by the receiver (no reverse name for this
  # node's address), so delivery stays on IPv4 and goes out through the edge.
  services.postfix.settings.main.relayhost = lib.mkForce [ "[100.64.0.20]:2525" ];
  services.postfix.settings.main.inet_protocols = lib.mkForce "ipv4";

  networking.firewall.allowedTCPPorts = [ 25 465 587 143 993 ];

  # The guest root is rebuilt from the image on every start, so /var/vmail on
  # it is a spool that disappears with the next image. Move the maildirs onto
  # the persisted share (the host's /persist/vm-persists/<vm>), the same way
  # the k3s profile keeps /var/lib/rancher: a bind mount on the fixed path,
  # because dovecot's mail_home and the profile's subscription renderer both
  # spell /var/vmail out.
  #
  # First deployment needs the old spool seeded, or the mount hides it:
  #   rsync -aHAX /var/vmail/ /persist/var/vmail/
  # while the old path is still active (see docs/backup.md).
  systemd.tmpfiles.rules = [ "d /persist/var/vmail 0750 virtualMail virtualMail -" ];

  systemd.mounts = [
    {
      what = "/persist/var/vmail";
      where = "/var/vmail";
      type = "none";
      options = "bind";
      wantedBy = [ "local-fs.target" ];
      before = [ "postfix.service" "dovecot.service" ];
    }
  ];

  # The manager's health probe fails the whole image if *any* unit is failed.
  # This service waits for a SOPS secret and can lose that race on first boot,
  # so it retries instead of leaving a failed unit behind.
  systemd.services."${config.networking.hostName}-mail-runtime-config" = {
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
  };
}
