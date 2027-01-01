{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  # Public keys of the dedicated remote-builder identities for the hosts allowed
  # to offload builds to this builder. Each client generates this with
  # `sudo ssh-keygen -t ed25519 -N "" -f /root/.ssh/id_remote-builder` and
  # records the resulting .pub under ssh-keys/deadbeef/remote-builder/<host>/ via
  # ssh-keys/manifest.json (see profiles.nixos.nix.remote-builder-client).
  sshKeys = import (relativeRepo.sourceModule "library/ssh-keys.nix") { inherit lib relativeRepo; };
in
{
  imports = [
    profiles.nixos.ssh.s-agents-authorized-keys
    profiles.nixos.boot.lanzaboote
    profiles.nixos.nix.prebuild-authority
    profiles.nixos.server.dell-vm-host
    profiles.nixos.users.sudo-nopasswd
    profiles.nixos.server.no-sleep
    profiles.nixos.server.weekly-auto-upgrade
    profiles.nixos.llm-clients.agents
    profiles.nixos.network.nebula-mesh
    profiles.nixos.virtualization.pci-passthrough
    profiles.nixos.nix.remote-builder-server
    profiles.nixos.backup.nas-mirror
    profiles.nixos.backup.offsite-push
    profiles.nixos.mail.status-report

    ./libvirt.nix
    ./k3s-guest-identity.nix
    ../k3s-guest-image-builder.nix
    ./nixos-shell-servers
    ./hardware
    ./connect-nas
  ];

  # Sign every path this builder realises with the fleet cache key, so a client
  # running `require-sigs` can copy a build here to itself:
  #
  #   error: cannot add path ... because it lacks a signature by a trusted key
  #
  # Without a signature the copy step of `nixos-rebuild --target-host` fails even
  # though the build succeeded -- the gap prebuild-authority.nix documented. It is
  # the same key s-sigma signs with, and `.sops.yaml` grants s-tau the key
  # explicitly (not by widening the general rule).
  sops.secrets.nix-cache-signing-key = {
    sopsFile = relativeRepo.sourcePath "secrets/s-cache-signing-key.yaml";
    key = "nix-binary-cache-secret-key";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  # Per-machine status updates go from this host's own mailbox to the
  # SOPS-resolved issue inbox; no central SSH/root probe from s-agents.
  local.mail.statusReport = {
    enable = true;
    checks = [
      {
        id = "failed-systemd-units";
        kind = "command_output_empty";
        command = [ "systemctl" "--failed" "--no-legend" "--plain" ];
        timeout = 30;
      }
      {
        id = "vm-fleet";
        kind = "command_output_empty";
        command = [ "/run/current-system/sw/bin/nixos-shell-vm-fleet-check" ];
        timeout = 120;
      }
    ];
  };

  local.k3sGuestImageBuilder = {
    enable = true;
    guests = [ "s-k3s-tau" "s-k3s-tau-prod" "s-k3s-tau-testing" ];
    webGuests = [ "s-k3s-tau-prod" ];
  };

  local.nix.remoteBuilderServer = {
    enable = true;
    cacheSigningKeyFile = config.sops.secrets.nix-cache-signing-key.path;
    clients = {
      l-envil.keys = sshKeys.trustedKeysFor "remote-builder/l-envil";
      l-esp.keys = sshKeys.trustedKeysFor "remote-builder/l-esp";
      l-portal.keys = sshKeys.trustedKeysFor "remote-builder/l-portal";
      s-gamma.keys = sshKeys.trustedKeysFor "remote-builder/s-gamma";
      # s-nodus (BPI-R4 Pro 4E) is a 4-core aarch64 board that cannot build its
      # own QEMU-inclusive closure within its 4 GiB of RAM.
      s-nodus.keys = sshKeys.trustedKeysFor "remote-builder/s-nodus";
      # Peer servers rebuild each other, so each trusts the other's remote-builder identity.
      s-sigma.keys = sshKeys.trustedKeysFor "remote-builder/s-sigma";
    };
  };

  # Second warmer, twelve hours after s-sigma's run: by then s-sigma has the
  # closure, so this host copies it, and only what neither host has is built.
  # The profile adds a random delay on top so the two runs never coincide.
  local.nix.prebuild = {
    enable = true;
    schedule = "15:30";
    copyPeers = [ "ssh-ng://nix-ssh@100.64.0.16" ];
  };

  boot.swraid = {
    # Disko creates the LUKS container on this mdraid array; the initrd must
    # assemble it before cryptsetup can find the root device UUID.
    enable = true;
    mdadmConf = ''
      ARRAY /dev/md/root metadata=1.2 UUID=82520a72:9a366735:99afae75:870b517f
      PROGRAM ${pkgs.coreutils}/bin/true
    '';
  };

  local.virtualization.pciPassthrough = {
    enable = true;
    dmaEntryLimit = 1048576;
    devices.tesla-p100 = {
      pciAddress = "0000:03:00.0";
      vmName = "s-llm-inference";
      lateHotplug = {
        enable = true;
        memoryReserve = "32M";
        prefetchableMemoryReserve = "32G";
      };
    };
  };

  # Lanzaboote/Secure Boot is shared with the laptops via
  # profiles.nixos.boot.lanzaboote (which also owns the systemd initrd and the
  # "stock systemd-boot must not install itself" guard).
  #
  # pkiBundle takes the profile default, /persist/var/lib/sbctl -- the path
  # sbctl itself writes. This host previously pinned /persist/etc/secureboot,
  # which provisioning populated by *copying* /persist/var/lib/sbctl into it;
  # on s-sigma the two trees were verified byte-identical (`diff -rq` clean), so
  # either path signs correctly and the duplicate copy can be dropped.
  #
  # No autoGenerateKeys: the bundle is imported with the firmware policy already
  # enrolled, not generated on first boot.
  local.boot.lanzaboote = {
    enable = true;
  };

  # The guests' /persist is a subdirectory of this host's /persist, so the
  # snapshot reads it directly. The mail spool and the k3s control-plane state
  # are the two things here that cannot be rebuilt from the repository.
  local.backup.offsite = {
    enable = true;
    target = "100.64.0.15";
    port = 48730;
    sources = [
      {
        name = "s-k3s-tau-snapshots";
        path = "/persist/vm-persists/s-k3s-tau/var/lib/rancher/k3s/server/db/snapshots";
      }
      {
        name = "s-k3s-tau-prod-snapshots";
        path = "/persist/vm-persists/s-k3s-tau-prod/var/lib/rancher/k3s/server/db/snapshots";
      }
    ];
  };

  local.backup.nasMirror = {
    enable = true;
    sources = [
      {
        name = "s-k3s-tau/k3s-server";
        path = "/persist/vm-persists/s-k3s-tau/var/lib/rancher/k3s/server";
        # The datastore is external etcd; the k3s-etcd-snapshot timer writes
        # consistent etcd snapshots under db/snapshots/, which stay included.
      }
      {
        name = "s-k3s-tau-prod/k3s-server";
        path = "/persist/vm-persists/s-k3s-tau-prod/var/lib/rancher/k3s/server";
        # Production cluster server state + its daily external-etcd snapshots.
      }
      {
        name = "s-k3s-tau/mail";
        path = "/persist/vm-persists/s-k3s-tau/var/vmail";
        optional = true;
      }
    ];
  };

  system.stateVersion = "25.11";
}
