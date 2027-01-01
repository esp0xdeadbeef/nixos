{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
{
  local.ssh.authorizedKeysCleanup.enable = true;

  # The classifier requires its exact model to be present on the s-llm-inference
  # Ollama endpoint (`/api/tags` probe before classifying). That host's
  # ollama-model-loader runs with syncModels, so a model removed from the heavy
  # set is deleted from the shared store and the classifier stops working.
  # Fail at evaluation time instead of discovering it on the next timer tick.
  assertions = [
    {
      assertion = lib.elem config.profiles.mail.classifier.ollama.model profiles.nixos.llm.model-sets.heavy;
      message = "The mail classifier's Ollama model must be part of profiles.nixos.llm.model-sets.heavy (served by s-llm-inference); syncModels removes anything undeclared.";
    }
  ];

  imports = [
    (relativeRepo.module "profiles/nixos/ssh/authorized-keys-cleanup.nix")
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
    profiles.nixos.mail.mailbox-sets
    profiles.nixos.mail.classifier
  ];

  # This service VM consumes only explicitly declared mailbox runtime secrets.
  # It does not need the interactive per-host password secret.
  local.nixosShellHost.secrets.enable = false;
  local.users.primary.name = "deadbeef";

  # This VM has no root SSH identity. Its SOPS identity is the standalone age
  # key provisioned at /persist/root/.config/sops/age/keys.txt, whose public
  # key is the &s-mail-classifier anchor in .sops.yaml.  The inherited
  # persist-root-ssh profile points at a non-existent
  # /persist/root/.ssh/id_ed25519, which made sops-install-secrets emit an
  # empty /run/secrets.d/age-keys.txt and fail to decrypt every mailbox secret.
  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";
  sops.age.sshKeyPaths = lib.mkForce [ ];

  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;

  local.mail.mailboxSets = {
    enable = true;
    # New hosted mailbox-set secrets are automatically included. Account
    # secrets retain their explicit server-side security allow-list.
    names = null;
    accountNames = profiles.mail.inventory.hostedMailAccounts;
  };

  profiles.mail.classifier = {
    enable = true;
    dryRun = false;
    timer.enable = true;
    # New mail is filed into Trash by the mail host and promoted by the
    # classifier; a failed message is retried a bounded number of times and
    # then quarantined so the account never stalls.
    trashFirst = true;

    ollama = {
      baseUrl = "http://192.168.3.11:11434";
      model = "qwen3.5:9b-q4_K_M";
    };
  };

  # VLAN 2 keeps the normal Internet/IMAP path. A route-free DHCP lease on
  # VLAN 3 provides direct L2 access to the Ollama endpoint without making this
  # VM a router or changing the production router policy.
  systemd.network.networks."30-vlan3" = {
    networkConfig = {
      DHCP = lib.mkForce "ipv4";
      IPv6AcceptRA = lib.mkForce "no";
      LinkLocalAddressing = lib.mkForce "no";
    };
    dhcpV4Config = {
      UseDNS = false;
      UseRoutes = false;
    };
  };

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 0;
    "net.ipv6.conf.all.forwarding" = 0;
  };

  virtualisation = {
    cores = lib.mkForce 2;
    memorySize = lib.mkForce (2 * 1024);
    diskSize = lib.mkForce (8 * 1024);
  };

  system.stateVersion = lib.mkForce "26.05";
}
