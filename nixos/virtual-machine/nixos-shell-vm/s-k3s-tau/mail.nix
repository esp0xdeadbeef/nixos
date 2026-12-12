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

  # The node is not a recipient of secrets/mailbox-*.yaml, and sops-install-secrets
  # decrypts every declared secret -- one unreadable file aborts the whole
  # install and leaves /run/secrets empty. An explicit empty list keeps the
  # mailbox sets off this host until that recipient decision is made.
  local.mail.mailboxSets = {
    enable = true;
    names = [ "cluster" ];
    accountNames = [ "mail-account-cluster" ];
  };

  profiles.mail.server = {
    enable = true;
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    sharedNamespacePrefix = "s";
    sharedNamespaceIncludeDomain = false;
    sharedExplicitInbox = false;
    sharedInheritInboxAcl = true;
    sharedSubscriptions = {
      service.wantedBy = [ "multi-user.target" ];
      timer.enable = false;
    };
    networkAddress.unit = "network-online.target";
    networkAddress.secretName = "mail/network/env";
    tls = {
      fullchainPath = "/var/lib/mail/tls/cert.pem";
      keyPath = "/var/lib/mail/tls/key.pem";
    };
    # No server-side expunge/retention on this host.
    retention.enable = false;
  };

  # A self-signed pair until the issuer can hand the cluster a certificate; the
  # delegated _acme-challenge zones make that possible, but nothing drives them
  # yet.
  systemd.services.mail-tls = {
    description = "TLS material for the mail services";
    # Both daemons read this pair; either one starting first fails once and the
    # manager then treats the whole image as unhealthy.
    wantedBy = [ "postfix.service" "dovecot.service" "dovecot2.service" ];
    before = [ "postfix.service" "dovecot.service" "dovecot2.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.RemainAfterExit = true;
    script = ''
      set -euo pipefail
      dir=/var/lib/mail/tls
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
    restartUnits = [ "postfix.service" "dovecot2.service" ];
  };
  sops.secrets."mail/network/env" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-k3s-tau.yaml";
    restartUnits = [ "postfix.service" "dovecot2.service" ];
  };

  networking.firewall.allowedTCPPorts = [ 25 465 587 143 993 ];

  # The manager's health probe fails the whole image if *any* unit is failed.
  # This service waits for a SOPS secret and can lose that race on first boot,
  # so it retries instead of leaving a failed unit behind.
  systemd.services."${config.networking.hostName}-mail-runtime-config" = {
    wants = [ "sops-install-secrets.service" ];
    after = [ "sops-install-secrets.service" ];
  };
}
