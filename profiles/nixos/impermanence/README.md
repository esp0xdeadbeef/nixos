# Shared impermanence profile

Import `profiles.nixos.impermanence.default` from hosts that use `/persist`.
The profile centralizes the standard btrfs root rotation, SSH host key
persistence, system state, and `deadbeef` home state.

`/root` is still persisted as a whole directory for compatibility with the
current hosts and is forced to mode `0700`. This keeps SOPS age keys and root
SSH state stable without exposing root's home as a default `0755` persist bind.
Do not add overlapping `users.root` mounts unless `/root` is first split into
explicit subpaths.

Common host overrides:

```nix
local.impermanence = {
  enable = true;
  rootMapperName = "crypted";
  extraSystemDirectories = [ "/etc/nebula" ];
};
```

## Feature contributions

A feature that owns persistent state declares it through
`local.impermanence.contributions.<name>` instead of the host adding paths to
`extraUserDirectories` / `extraSystemDirectories`:

```nix
config = lib.mkIf cfg.enable {
  local.impermanence.contributions.<name> = {
    userDirectories = [ ".local/share/thing" ];
    userFiles = [ ".config/thing/token" ];
    noCowUserDirectories = [ ".local/share/thing" ];
    systemDirectories = [ "/var/lib/thing" ];
    systemFiles = [ "/etc/thing.conf" ];
    tmpfiles = [ "d /persist/var/lib/thing 0700 thing thing -" ];
  };
};
```

This profile only consumes the merged contributions: it never inspects
`environment.systemPackages` or another module's `enable` option to decide what
to persist. Enabling the feature is enough, and the feature — not this profile —
owns the knowledge of which paths it needs. See
`profiles/nixos/gaming/steam.nix` for a worked example (Steam plus the driver
shader caches that keep CS2 from re-staging its pipeline cache every boot).

For hosts where the LUKS mapper is named `root`:

```nix
local.impermanence.rootMapperName = "root";
```

TPM, Clevis/Tang, and other unlock-specific settings belong in the host's boot
or disk-unlock modules, not in this impermanence profile.
