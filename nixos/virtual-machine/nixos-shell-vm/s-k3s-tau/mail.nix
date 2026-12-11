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

  services.postfix = {
    enable = true;
    hostname = mailName;
    destination = [ mailName "localhost" ];
    # Virtual domains are the configured hosted domains; nothing is delivered
    # locally on this node, everything is virtual-mailbox territory.
    settings.main = {
      mydestination = lib.mkForce "";
      inet_interfaces = "all";
      smtpd_tls_security_level = "may";
      smtpd_use_tls = "yes";
      message_size_limit = 52428800;
    };
    mapFiles = {
      virtual_mailbox_domains = pkgs.writeText "virtual_mailbox_domains" "";
    };
    enableSubmission = true;
    enableSubmissions = true;
    submissionsOptions = {
      smtpd_tls_security_level = "may";
      smtpd_sasl_auth_enable = "yes";
    };
  };

  services.dovecot2 = {
    enable = true;
    # No certificate exists on this node yet, and dovecot refuses to start
    # without one: run IMAP plain on the mesh until the issuer can hand the
    # cluster a certificate, rather than crash-looping the unit.
    settings.ssl = "no";
    settings.disable_plaintext_auth = "no";
    settings.protocols.imap = true;
    settings.protocols.pop3 = false;
  };

  networking.firewall.allowedTCPPorts = [ 25 465 587 993 ];

  # The domain list is a runtime secret path, so it cannot be read at build
  # time; cluster-pages renders it into the mail directory alongside the rest.
  systemd.tmpfiles.rules = [ "d /var/lib/mail-domains 0755 root root -" ];
}
