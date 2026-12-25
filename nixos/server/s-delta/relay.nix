# Outbound SMTP relay for the mesh.
#
# The cluster nodes cannot deliver to the public internet on their own: their
# IPv4 egress is blocked on the submission port and their IPv6 egress has no
# reverse name, which receivers refuse. This box has a working IPv4 path with a
# reverse name, so it accepts mail from the mesh on a private port and relays it.
#
# Port 25 on this host belongs to the ingress stream proxy (inbound MX), so the
# relay listens on a separate port and is never exposed publicly.
{ config, lib, pkgs, relativeRepo, ... }:
let
  relayTransport = pkgs.writeShellScript "s-delta-relay-transport" ''
    set -eu
    host=$(${pkgs.coreutils}/bin/cat ${config.sops.secrets."mail/helo".path})
    domain="''${host#mail.}"
    test -n "$domain"
    {
      printf '%s smtp:[mail.mail.svc.cluster.local]:25\n' "$domain"
      for env_file in ${lib.concatMapStringsSep " " (name: lib.escapeShellArg config.sops.secrets.${name}.path) [ "mailbox-001-env" "mailbox-002-env" "mailbox-003-env" ]}; do
        [ -r "$env_file" ] || continue
        while IFS='=' read -r key value; do
          [ "$key" = "MAILBOX_DOMAIN" ] || continue
          [ -n "$value" ] || continue
          value="''${value#\'}"
          value="''${value%\'}"
          value="''${value#\"}"
          value="''${value%\"}"
          printf '%s smtp:[mail.mail.svc.cluster.local]:25\n' "$value"
        done < "$env_file"
      done
    } | ${pkgs.coreutils}/bin/sort -u > /etc/postfix/transport
    ${pkgs.postfix}/bin/postmap /etc/postfix/transport
  '';
in
{
  services.postfix = {
    enable = true;
    # Port 25 belongs to the ingress stream proxy; postfix must not try to bind
    # it. The relay is the only listener this host needs.
    enableSmtp = false;
    enableSubmission = false;
    enableSubmissions = false;

    settings = {
      main = {
        # The HELO name is a deployment fact, not a constant: read it from SOPS
        # and write it after the generated main.cf, so it survives rebuilds.
        myhostname = "localhost.invalid";
        mydestination = "";
        mynetworks = [ "100.64.0.0/16" "100.66.0.0/16" "127.0.0.0/8" ];
        inet_interfaces = "all";
        smtpd_relay_restrictions = [ "permit_mynetworks" "reject_unauth_destination" ];
        smtpd_helo_required = true;
        message_size_limit = 52428800;
        # deliver over IPv4 only: this host has a reverse name on IPv4 and none
        # on IPv6, and receivers refuse the IPv6 path for that reason.
        inet_protocols = "ipv4";
        transport_maps = [ "hash:/etc/postfix/transport" ];
      };

      # Exactly one listening service: the mesh relay. No smtp (25) here, that
      # port is the ingress proxy.
      master."2525" = {
        type = "inet";
        private = false;
        command = "smtpd";
      };

      # `enableSmtp = false` also removes the outbound transport from
      # master.cf, which leaves the relay saying "mail transport unavailable".
      # Declare the delivery agent explicitly.
      master.smtp = {
        type = "unix";
        privileged = false;
        command = "smtp";
      };
      master.relay = {
        type = "unix";
        privileged = false;
        command = "smtp";
        args = [ "-o" "smtp_fallback_relay=" ];
      };
      master."retry" = {
        type = "unix";
        privileged = false;
        command = "error";
      };
    };
  };

  sops.secrets."mail/helo" = {
    sopsFile = relativeRepo.sourcePath "secrets/s-delta.yaml";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "postfix-setup.service" "postfix.service" ];
  };

  sops.secrets."mailbox-001-env" = {
    sopsFile = relativeRepo.sourcePath "secrets/mailbox-001.yaml";
    key = "mailbox/env";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "postfix-setup.service" "postfix.service" ];
  };

  sops.secrets."mailbox-002-env" = {
    sopsFile = relativeRepo.sourcePath "secrets/mailbox-002.yaml";
    key = "mailbox/env";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "postfix-setup.service" "postfix.service" ];
  };

  sops.secrets."mailbox-003-env" = {
    sopsFile = relativeRepo.sourcePath "secrets/mailbox-003.yaml";
    key = "mailbox/env";
    owner = "root";
    group = "root";
    mode = "0400";
    restartUnits = [ "postfix-setup.service" "postfix.service" ];
  };

  systemd.services.postfix-setup.path = [ pkgs.postfix pkgs.coreutils ];

  systemd.services.postfix-setup.serviceConfig.ExecStartPost = [
    "${pkgs.bash}/bin/bash -c 'postconf -e \"myhostname=$(${pkgs.coreutils}/bin/cat ${config.sops.secrets."mail/helo".path})\"'"
    relayTransport
  ];

  networking.firewall.allowedTCPPorts = [ 2525 ];
}
