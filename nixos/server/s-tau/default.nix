{ lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  # Public keys of the dedicated remote-builder identities for the hosts allowed
  # to offload builds to this builder. Each client generates this once with
  # `sudo ssh-keygen -t ed25519 -N "" -f /root/.ssh/id_remote-builder` and
  # commits the resulting .pub here (see profiles.nixos.nix.remote-builder-client).
  remoteBuilderKeyFor = host: lib.fileContents (relativeRepo.sourceModule "ssh-keys/deadbeef/remote-builder/${host}.pub");
in
{
  imports = [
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

    ./libvirt.nix
    ./nixos-shell-servers
    ./hardware
    ./connect-nas
  ];

  local.nix.remoteBuilderServer = {
    enable = true;
    emulateSystems = [ "aarch64-linux" ];
    clients = {
      l-envil.key = remoteBuilderKeyFor "l-envil";
      l-esp.key = remoteBuilderKeyFor "l-esp";
      l-portal.key = remoteBuilderKeyFor "l-portal";
      s-gamma.key = remoteBuilderKeyFor "s-gamma";
      # s-nodus (BPI-R4 Pro 4E) is a 4-core aarch64 board that cannot build its
      # own QEMU-inclusive closure within its 4 GiB of RAM.
      s-nodus.key = remoteBuilderKeyFor "s-nodus";
      # Peer servers rebuild each other, so each trusts the other's remote-builder identity.
      s-sigma.key = remoteBuilderKeyFor "s-sigma";
    };
  };

  # Pull mirror of the fleet cache (`improvement.md`, "Multi-site build
  # coordination"): s-sigma is the single BUILD authority, this host only copies
  # what it realised, so two timers can never start the same derivations.
  #
  # Runs after the authority's 03:30 tick; a lock with nothing new costs one
  # hash comparison, and a path the authority has not published yet fails the
  # run and is retried tomorrow rather than built here.
  local.nix.prebuild = {
    enable = true;
    # Twelve hours after the authority's 03:30, so the pull window can never
    # overlap the build window; the profile adds a random delay on top.
    schedule = "15:30";
    mirrorFrom = "http://100.64.0.16:5000";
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

  system.stateVersion = "25.11";
}
