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

  # Existing testing-mailbox credentials, already encrypted to s-agents in
  # SOPS. They provide SMTP host/user/password without adding a new secret.
  # The operator recipient defaults to the existing operator address and can be
  # overridden with SECRET_ALERT_TO in the service environment or an optional
  # /run/secrets/operator-email.
  sops.secrets = {
    "secret-alert-mail-account-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/secret-alert-mail-account-env";
      sopsFile = relativeRepo.sourcePath "secrets/mail-account-001.yaml";
      key = "mail/account/env";
    };

    "secret-alert-mailbox-env" = {
      owner = "deadbeef";
      group = "users";
      mode = "0400";
      path = "/run/secrets/secret-alert-mailbox-env";
      sopsFile = relativeRepo.sourcePath "secrets/mailbox-001.yaml";
      key = "mailbox/env";
    };
  };

  systemd.tmpfiles.rules = [
    "f /persist/agent-queue/secret-audit.jsonl 0600 deadbeef users -"
  ];
}
