{ lib
, profiles
, relativeRepo
, config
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
    profiles.nixos.server.dell-vm-host
    profiles.nixos.users.sudo-nopasswd
    profiles.nixos.server.no-sleep
    profiles.nixos.server.weekly-auto-upgrade
    profiles.nixos.llm-clients.cache
    profiles.nixos.network.nebula-mesh
    profiles.nixos.nix.cache-server
    profiles.nixos.nix.prebuild-authority
    profiles.nixos.nix.remote-builder-client
    profiles.nixos.nix.remote-builder-server
    profiles.nixos.backup.nas-mirror
    profiles.nixos.backup.offsite-push
    profiles.nixos.containers.k3s-supply-layer
    profiles.nixos.mail.status-report

    ./libvirt.nix
    ../../pentest-lab/ludus-lab.nix
    ./k3s-guest-identity.nix
    ../k3s-guest-image-builder.nix
    ./nixos-shell-servers
    ./hardware
    ./connect-nas
    ./github-token.nix
    ./nebula-rollback-guard.nix
  ];

  # Binary-cache signing key for this builder (see cacheSigningKeyFile below).
  # Persisted in SOPS, NOT generated per boot: regenerating it would invalidate
  # the signature of every path signed under the previous key.
  sops.secrets.nix-cache-signing-key = {
    sopsFile = relativeRepo.sourcePath "secrets/s-sigma-root.yaml";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  # The fleet binary cache. s-sigma is the natural host for it: it already has a
  # nebula identity, SOPS access, and the 64 cores that realise the closures.
  #
  # The signing key is generated ONCE (`nix-store --generate-binary-cache-key
  # s-cache-1`) and stored encrypted in
  # `secrets/general-binary-cache-signing-key.yaml`. It must never be
  # regenerated per boot: paths signed by a previous key become untrusted, so a
  # per-boot key invalidates the whole cache and poisons clients with signatures
  # they cannot verify.
  sops.secrets.s-cache-signing-key = {
    sopsFile = relativeRepo.sourcePath "secrets/s-cache-signing-key.yaml";
    # sops-nix derives the lookup key from the ATTRIBUTE name by default, which
    # is `s-cache-signing-key`. The file's key is
    # `nix-binary-cache-secret-key`, so without this the whole manifest fails to
    # build with "the key 's-cache-signing-key' cannot be found" -- which is an
    # evaluation-time-green, build-time-red failure that blocked the 2026-11-29
    # auto-upgrade on this host.
    key = "nix-binary-cache-secret-key";
    owner = "root";
    group = "root";
    mode = "0400";
  };

  local.k3sSupplyLayer = {
    enable = true;
  };

  # Autonomous host-level Nebula rollback guard: when the lighthouse stays
  # unreachable past the configured consecutive-failure/time threshold after
  # boot, switch back to the known-good gen-1446 closure non-interactively.
  local.nebulaRollbackGuard = {
    enable = true;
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
        id = "nebula-overlay";
        kind = "command_output_empty";
        command = [
          "/run/current-system/sw/bin/nebula-overlay-check"
        ];
        timeout = 40;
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
    guests = [ "s-k3s-sigma" "s-k3s-sigma-prod" "s-k3s-sigma-testing" ];
    webGuests = [ "s-k3s-sigma-prod" ];
  };

  local.nix.cacheServer = {
    enable = true;
    # Nebula address of this host. Binding to 0.0.0.0 would put an
    # HTTP store on the LAN, and clients would trust paths from it because the
    # signing key is ours.
    bindAddress = "100.64.0.16";
    secretKeyFile = config.sops.secrets.s-cache-signing-key.path;
  };

  # The single prebuild authority for the fleet.
  #
  # The fleet build coordination contract requires exactly one
  # authority: two independent timers enumerate the same closure and start the
  # same derivations concurrently, and nothing in harmonia offers a claim or
  # lock, so duplicate work is the default rather than the exception. s-sigma is
  # the authority because it is the host that realises the cross x86_64
  # closures for aarch64 targets and has the RAM to evaluate the router configs (measured: a normal
  # guest costs ~1 GiB, a router config ~21 GiB, so this is not a job for a
  # laptop or a 16 GiB CI runner).
  #
  # s-tau is deliberately NOT an authority: it is the mirror and the fallback
  # builder. See `profiles/nixos/nix/prebuild-authority.nix`.
  local.nix.prebuild = {
    enable = true;
    # Daily, keyed by the flake.lock hash: a tick with no lock change exits after
    # one hash comparison, so the timer's frequency is not the cost.
    #
    # First in the pair (s-tau runs twelve hours later), so it is usually the one
    # that builds; s-tau copies from it, and this host copies from s-tau for
    # anything s-tau already had.
    schedule = "03:30";
    copyPeers = [ "ssh-ng://nix-ssh@100.64.0.17" ];
  };

  # Offload to the other R730.
  #
  # Measured on 2026-11-12: s-sigma was pinned at load ~76 while s-tau sat ~96%
  # idle with 482 GiB of RAM free, and *both* hosts had `builders` empty -- so
  # every build was local and the idle capacity did nothing. The target side was
  # already wired (`clients.s-sigma.key` in s-tau's remote-builder-server), so
  # this is a client-side change only; s-tau does not sign, so no
  # `trustedBuilderKeys` entry is needed for its build results.
  #
  # Deliberately narrower than the shared builder default: the measured idle
  # capacity is s-tau. A 64-core server dispatching to l-envil/l-esp/l-portal
  # would make an interactive laptop -- or l-portal, a 2-job SoC -- the
  # bottleneck of its own build, which s-tau can always do better.
  local.nix.remoteBuilderClient = {
    self = "s-sigma-builder";
    class = "server";
    excludeBuilders = [
      "l-envil-builder"
      "l-esp-builder"
    ];

    # 64 cores. The shared default of 8 leaves most of the machine idle, which
    # is the whole reason this offload exists.
    builders.s-tau-builder.maxJobs = 64;
  };

  local.nix.remoteBuilderServer = {
    enable = true;
    # Sign every path realised here so clients can copy a builder output to
    # themselves with `require-sigs` still on (the default). Without this a
    # `nixos-rebuild --target-host` to a client fails with "cannot add path ...
    # because it lacks a signature by a trusted key": the client only trusts
    # cache.nixos.org-1, and a locally-built path carries no signature at all.
    # The public half goes in each client's
    # local.nix.remoteBuilderClient.trustedBuilderKeys.
    cacheSigningKeyFile = config.sops.secrets.nix-cache-signing-key.path;
    clients = {
      l-envil.keys = sshKeys.trustedKeysFor "remote-builder/l-envil";
      l-esp.keys = sshKeys.trustedKeysFor "remote-builder/l-esp";
      l-portal.keys = sshKeys.trustedKeysFor "remote-builder/l-portal";
      s-gamma.keys = sshKeys.trustedKeysFor "remote-builder/s-gamma";
      # s-nodus (BPI-R4 Pro 4E): 4-core aarch64 board with 4 GiB of RAM.  Its
      # large closures -- the QEMU-inclusive one especially -- cannot be built
      # on the board, so it offloads here.  Small config derivations still
      # build locally (nix.settings.max-jobs = 2) so the board can bootstrap
      # when no builder is reachable.
      s-nodus.keys = sshKeys.trustedKeysFor "remote-builder/s-nodus";
      # Peer servers rebuild each other, so each trusts the other's remote-builder identity.
      s-tau.keys = sshKeys.trustedKeysFor "remote-builder/s-tau";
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

  local.pentestLab.ludus.enable = true;

  # This host runs the s-k3s-sigma control-plane VM. Its Longhorn replica
  # image and etcd member data live on the VM state disk; the persisted k3s
  # server tree (TLS material, manifests, snapshots) is backed up here.
  local.backup.offsite = {
    enable = true;
    target = "100.64.0.15";
    port = 48730;
    sources = [
      {
        name = "s-k3s-sigma-snapshots";
        path = "/persist/vm-persists/s-k3s-sigma/var/lib/rancher/k3s/server/db/snapshots";
      }
      {
        name = "s-k3s-sigma-prod-snapshots";
        path = "/persist/vm-persists/s-k3s-sigma-prod/var/lib/rancher/k3s/server/db/snapshots";
      }
      {
        name = "s-k3s-sigma-testing-snapshots";
        path = "/persist/vm-persists/s-k3s-sigma-testing/var/lib/rancher/k3s/server/db/snapshots";
      }
    ];
  };

  local.backup.nasMirror = {
    enable = true;
    sources = [
      {
        # Shared/preprod-testing cluster server state, including daily etcd
        # snapshots under db/snapshots/.
        name = "s-k3s-sigma/k3s-server";
        path = "/persist/vm-persists/s-k3s-sigma/var/lib/rancher/k3s/server";
      }
      {
        # Production cluster server state, including its dedicated external
        # etcd snapshots, rendered manifests and k3s credentials.
        name = "s-k3s-sigma-prod/k3s-server";
        path = "/persist/vm-persists/s-k3s-sigma-prod/var/lib/rancher/k3s/server";
      }
      {
        name = "s-k3s-sigma-testing/k3s-server";
        path = "/persist/vm-persists/s-k3s-sigma-testing/var/lib/rancher/k3s/server";
      }
      {
        # The accounting NAS spool: admin-app is pinned to s-k3s-sigma and
        # mounts this node's /var/lib/rancher/k3s/storage as
        # /var/lib/accounting-nas.  Do not make this optional: a missing
        # source would otherwise silently skip the accounting archive.
        name = "s-k3s-sigma/k3s-storage";
        path = "/persist/vm-persists/s-k3s-sigma/var/lib/rancher/k3s/storage";
      }
    ];
  };

  system.stateVersion = "25.11";
}
