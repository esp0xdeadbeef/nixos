{ pkgs, relativeRepo, ... }:
let
  secretAlertMail = pkgs.writeShellApplication {
    name = "secret-alert-mail";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
    ];
    text = ''
      exec python3 ${./secret-alert-mail.py} "$@"
    '';
  };
in
{
  environment.systemPackages = [ secretAlertMail ];

  # SMTP sender credentials and the runtime-resolved operator/infra mail-lane
  # mailbox metadata, all encrypted to s-agents in SOPS. The operator recipient
  # defaults to the hosted mailbox catchall and the infra alert recipient to the
  # dedicated account localpart, both resolved from these decrypted files.
  sops.secrets = {
    "secret-alert-mail-account-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/secret-alert-mail-account-env";
      sopsFile = relativeRepo.sourcePath "secrets/mail-account-s-agents.yaml";
      key = "mail/account/env";
    };

    "secret-alert-mailbox-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/secret-alert-mailbox-env";
      sopsFile = relativeRepo.sourcePath "secrets/mailbox-011.yaml";
      key = "mailbox/env";
    };

    "mail-lane-mailbox-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/mail-lane-mailbox-env";
      sopsFile = relativeRepo.sourcePath "secrets/mailbox-011.yaml";
      key = "mailbox/env";
    };

    "mail-lane-issue-account-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/mail-lane-issue-account-env";
      sopsFile = relativeRepo.sourcePath "secrets/mail-account-005.yaml";
      key = "mail/account/env";
    };

    "mail-lane-infra-account-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/mail-lane-infra-account-env";
      sopsFile = relativeRepo.sourcePath "secrets/mail-account-006.yaml";
      key = "mail/account/env";
    };

    # Post-rotation notification recipient and portal domain. Both are resolved
    # from the SOPS rotation-notify document at runtime; neither value is a
    # Nix literal, CLI argument, log line or audit field.
    "rotation-notify-email" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/rotation-notify-email";
      sopsFile = relativeRepo.sourcePath "secrets/rotation-notify.yaml";
      key = "rotation/notify/email";
    };

    "rotation-notify-portal-domain" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/rotation-notify-portal-domain";
      sopsFile = relativeRepo.sourcePath "secrets/rotation-notify.yaml";
      key = "rotation/notify/portal-domain";
    };
  };
}
