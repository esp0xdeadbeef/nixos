{ profiles, ... }:

{
  imports = [
    profiles.nixos.impermanence.minimal
  ];

  # s-gamma's list (dkim, dovecot, knot, postfix, rspamd, vmail) is state for
  # services this host does not run. Only the ACME cache survives a reboot --
  # everything else here is rebuilt from the flake.
  profiles.impermanence.minimal = {
    enable = true;
    extraSystemDirectories = [
      "/var/lib/acme"
      # The authoritative server's DNSSEC keys: losing these breaks the DS at
      # the registry, so they are state, not something rebuilt from the flake.
      "/var/lib/knot"
      "/var/lib/etcd"
      "/var/lib/edge-dns"
    ];
  };
}
