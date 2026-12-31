{ config, lib, profiles, relativeRepo, ... }:
{
  imports = [
    profiles.nixos.mail.server
  ];

  # Outbound smarthost for the k3s mail workloads: the cluster sends mail here
  # over its own Nebula overlay and this host delivers it through its clean
  # public IPv4 path. Nothing public can reach 2525 (firewalled to the overlay
  # interfaces), and the k3s mail jobs have no direct SMTP egress or fallback to
  # s-delta. The listener is part of the existing s-gamma MTA so it keeps the
  # same rendered Postfix config and DKIM/remote-Helo identity while s-gamma is
  # still the live mail host; after cutover the same listener remains the relay.
  services.postfix.extraMasterConf = ''
    2525 inet n - n - - smtpd
  '';
  services.postfix.settings.main.mynetworks = lib.mkForce [
    "127.0.0.0/8"
    # Only the k3s server nodes (never the public edge or port), which are the
    # source addresses the cluster mail pod uses when it dials this relay.
    "100.66.0.21/32"
    "100.66.0.22/32"
    "100.67.0.23/32"
    "100.67.0.24/32"
    "100.68.0.21/32"
    "100.68.0.22/32"
  ];

  networking.firewall.extraCommands = lib.mkAfter ''
    set -eu
    for iface in nebula.preprod nebula.prod nebula.testing; do
      iptables -C INPUT -i "$iface" -p tcp --dport 2525 -j ACCEPT 2>/dev/null ||
        iptables -I INPUT 1 -i "$iface" -p tcp --dport 2525 -j ACCEPT
    done
  '';

  # The mail firewall surface is owned by this file (see README.md). SMTP must be
  # reachable from the outside world or inbound mail and DANE probing fail; the
  # submission and IMAP ports carry authenticated client traffic.
  networking.firewall.allowedTCPPorts = [
    25 # smtp      (inbound MX + DANE)
    465 # submissions (implicit TLS)
    587 # submission  (STARTTLS)
    143 # imap
    993 # imaps
  ];

  profiles.mail.server = {
    enable = true;
    sopsFile = relativeRepo.sourcePath "secrets/s-gamma-runtime.yaml";
    sharedNamespacePrefix = "s";
    # Sharing is same-domain only, so including the domain adds hierarchy
    # without disambiguating anything for an individual IMAP user. Keep the
    # selectable shared INBOX at s/<owner>, which is also the shape handled by
    # clients before multiple hosted mailbox sets were introduced.
    sharedNamespaceIncludeDomain = false;
    sharedExplicitInbox = false;
    sharedInheritInboxAcl = true;
    sharedSubscriptions = {
      service.wantedBy = [ "multi-user.target" ];
      timer.enable = false;
    };

    networkAddress.unit = "${config.networking.hostName}-network-addresses.service";

    tls = {
      fullchainPath = config.sGamma.certs.mail.fullchainPath;
      keyPath = config.sGamma.certs.mail.keyPath;
    };

    # Trash-first arrival: the operator-requested policy. New inbound mail is
    # filed into Trash by a Dovecot Sieve script at LMTP delivery and the
    # classifier promotes it to Inbox/Sorted on the next run. Nothing is
    # bounced, rejected or expunged, so a false positive stays recoverable.
    trashFirst = true;

    # Inbox cleanup is move-only. No account secret may enable server-side
    # expunge/retention on this host.
    retention = {
      enable = false;
      maxDays = config.local.mail.mailboxSets.retention.maxDays;
    };
  };
}
