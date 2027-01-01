{ inputs
, lib
, config
, pkgs
, profiles
, relativeRepo
, outputs
, vmSystem ? "x86_64-linux"
, ...
}:
let
  hostName = "s-router-cobalt-prod";
  # aarch64: this VM is meant to run on the BPI-R4 Pro 4E (MT7988A) under
  # KVM, so it must match the host architecture.  The whole GAMP pipeline
  # (CPM, realization model, nixos/wireguard/nebula renderers) is arch-generic
  # -- `system` is threaded through as a parameter and every layer exposes
  # aarch64-linux in libBySystem -- so this is the only change required.
  # The architecture is NOT hardcoded here: it defaults to x86_64-linux and is
  # overridden to aarch64-linux via `hostSystems` in flake.nix.
  system = vmSystem;
  modelSource = relativeRepo.sourceModule "prod-network/prod";
  # Eval-time directory listing (readDir): needs a real path (sourceModule).
  deviceDir = relativeRepo.sourceModule "prod-network/prod/secrets/devices";
  # Build-time sops inputs: keep the fileset snapshot (sourcePath) so the
  # generated sops manifest records the same store paths as before.
  deviceSopsDir = relativeRepo.sourcePath "prod-network/prod/secrets/devices";
  deviceIds =
    map
      (name: lib.removeSuffix ".sops.yaml" name)
      (builtins.filter
        (name: lib.hasSuffix ".sops.yaml" name)
        (builtins.attrNames (builtins.readDir deviceDir)));

  # The access containers that publish the per-device MAC reservations to
  # their DHCP server.
  deviceSecretAccessContainers = [
    "access-clients"
    "access-iot"
  ];

  vpnFields = [
    { field = "privateKey"; path = "private-key"; }
    { field = "endpoint"; path = "endpoint"; }
    { field = "presharedKey"; path = "preshared-key"; }
    { field = "publicKey"; path = "public-key"; }
    { field = "address"; path = "address"; }
    { field = "dns"; path = "dns"; }
  ];

  vpnSecrets = name: entry: {
    name = "cobalt-${name}-${entry.path}";
    value = {
      sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-vpn-${name}-fields.yaml";
      key = entry.field;
      path = "/run/secrets/${name}-${entry.path}";
    };
  };

  vmNics = [
    {
      nicId = "lan-trunk";
      bridge = "br-cobalt-lan";
    }
    {
      nicId = "wan";
      bridge = "br-cobalt-wan";
    }
  ];
in
{
  _module.args.sRouterProdProfile = {
    inherit modelSource;
    labSelector = null;
    productionSelector = hostName;
  };

  networking.hostName = lib.mkForce hostName;

  # Network diagram (nix-topology, profiles.nixos.topology).
  #
  # Build with:
  #   nix build .#nixosConfigurations.s-router-cobalt-prod.config.local.topology.output
  #
  # Interfaces are NOT declared here.  This guest's networking is rendered by
  # the network-* pipeline into systemd-networkd units, and nix-topology's
  # systemd-network extractor derives the interface graph from those units --
  # the same source of truth the guest actually runs.  Hand-listing VLANs or
  # bridges here would be a second copy that drifts from the renderer.
  #
  # Only the node identity and its role are stated (Cobalt site router (production) -- KVM guest on s-nodus).
  local.topology = {
    enable = true;
    hardwareInfo = "Cobalt site router (production) -- KVM guest on s-nodus";
  };

  # No per-VM secrets/<host>.yaml: this VM reuses the cobalt site's existing
  # secret files (same site, same devices), so opt out of the sops-provisioned
  # deadbeef password the nixos-shell-host base would otherwise expect at
  # secrets/s-router-cobalt-new.yaml.  Matches neon-prod/legacy-prod.
  local.users.deadbeefSops.enable = false;

  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    shell = pkgs.zsh;
  };

  imports = [
    outputs.nixosModules.containerNetworkDefaults
    profiles.nixos.topology.default

    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config-routers-without-network")

    (import ./renderers.nix {
      inherit
        inputs
        relativeRepo
        lib
        modelSource
        ;

      hostName = "s-router-cobalt-prod";
      # Production cobalt router: renders prod-network/prod against the
      # -prod pinned network-* inputs (same stability posture as
      # s-router-neon-prod), so a rebuild cannot follow an unpinned test revision.
      #
      # Distinct from s-router-cobalt-new, which tracks the default
      # (unstable/main) inputs and prod-network/testing.
      controlPlaneModelInput = inputs.network-control-plane-model-cobalt-prod;
      networkRealizationModelInput = inputs.network-realization-model-cobalt-prod;
      nixosRendererInput = inputs.network-renderer-nixos-cobalt-prod;
      nebulaRendererInput = inputs.network-renderer-nebula-cobalt-prod;
      wireguardRendererInput = inputs.network-renderer-wireguard-cobalt-prod;
      intentFileName = "intent-cobalt.nix";
      inventoryFileName = "inventory-cobalt.nix";
      inherit system vmNics;
      selectorFile = "nixos/virtual-machine/nixos-shell-vm/s-router-cobalt-prod/default.nix";
    })
  ];

  # Build/run this VM for the architecture selected above (default x86_64).
  # `system` above is only the value threaded into the GAMP renderers;
  # host-config-routers-without-network/vm-settings.nix hardcodes
  # nixpkgs.hostPlatform = "x86_64-linux" (these VMs were designed for the x86
  # Dell servers), so without mkForce the whole configuration is built for
  # x86_64 and the run-*-vm runner embeds x86_64 coreutils -> "Exec format
  # error" on the board.  l-portal sets hostPlatform the same way.
  nixpkgs.hostPlatform = lib.mkForce system;

  # vm-settings.nix sizes every router VM for the Dell servers (42 cores,
  # 40 GiB RAM, 20 GiB disk) and attaches it to the x86-only `vmbr4` bridge.
  # The board is a 4-core/4 GiB MT7988A, so override both to fit.
  #
  # NOTE: the QEMU NIC list is NOT set here.  The NixOS renderer owns
  # virtualisation.qemu.networkingOptions (FS-982-SMS-130) and emits it from
  # the `vmNics` platform binding above (lan-trunk -> br-cobalt-lan,
  # wan -> br-cobalt-wan).  Setting it here as well would duplicate the NICs.
  virtualisation = {
    cores = lib.mkForce 4;
    # 2 GiB is the guest's *maximum*: virtio-balloon (below) lets the host
    # reclaim the pages the guest is not using, so the guest can grow up to 2 GiB
    # but only occupies what it needs.  Without ballooning a fixed 2 GiB left the
    # 4 GiB host thrashing during forwarding.
    memorySize = lib.mkForce (1024 * 2);
    diskSize = lib.mkForce (8 * 1024);
    # virtio-balloon with free-page-reporting: the guest reports freed pages and
    # the host gets that RAM back automatically, so no fixed ballooning target
    # has to be guessed -- the guest shrinks/grows with its real working set.
    qemu.options = [
      "-device virtio-balloon-pci,free-page-reporting=on"
    ];
  };

  system.stateVersion = lib.mkForce "26.05";

  # sops-nix runs during initrd activation, before impermanence mounts the
  # persisted /root/.config/sops/age directory in stage 2.  Point it at the
  # backing file on /persist directly; the host-provided SSH key path remains
  # as a fallback for guests that have one provisioned.
  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";

  sops.secrets =
    (lib.listToAttrs (
      map
        (id: {
          name = "cobalt-device-${id}";
          value = {
            sopsFile = "${deviceSopsDir}/${id}.sops.yaml";
            key = "mac";
            format = "yaml";
            path = "/run/secrets/devices/${id}";
          };
        })
        deviceIds
    ))
    // (lib.listToAttrs (
      builtins.concatMap
        (name: map (vpnSecrets name) vpnFields)
        [ "onyx" "opal" ]
    ))
    // {
      "cobalt-wifi" = {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wifi.yaml";
        key = "";
        path = "/run/secrets/cobalt-wifi";
      };

      "cobalt-wan-mac" = {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wan-mac.yaml";
        key = "mac";
        format = "yaml";
        path = "/run/secrets/cobalt-wan-mac";
      };

      # FS-525 static core upstream (FS-540-HDS-010-SDS-010-SMS-025/035).
      # The core resolver's registered upstream source file: one address per
      # line, primary then failover. It lives only in SOPS; the renderer
      # materializes it into unbound's forward-zone plus the DNS egress
      # nftables allow-list, so no resolver address appears in this repo.
      "cobalt-dns-upstreams" = {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-dns-upstreams.yaml";
        key = "upstreams";
        format = "yaml";
        path = "/run/secrets/cobalt-dns-upstreams";
      };
    }
    # garnet overlay PKI + lighthouse endpoint for the cobalt core node
    # (FS-460-HDS-010-SDS-010-SMS-010). The Nebula renderer bind-mounts these
    # exact names into the core-vpn-garnet-cobalt container.
    // (lib.genAttrs
      [
        "nebula-profile-core-vpn-garnet-cobalt-ca-crt"
        "nebula-profile-core-vpn-garnet-cobalt-crt"
        "nebula-profile-core-vpn-garnet-cobalt-key"
        "garnet-lighthouse-endpoint4"
      ]
      (name: {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-garnet.yaml";
        format = "yaml";
      })
    );

  # The DHCP servers in the access containers read the per-device MAC
  # reservations from the host's SOPS materialization.
  containers = lib.mkMerge [
    (lib.genAttrs deviceSecretAccessContainers (name: {
      bindMounts = lib.mkMerge [
        (lib.listToAttrs (
          map
            (id: {
              name = "/run/secrets/devices/${id}";
              value = {
                hostPath = config.sops.secrets."cobalt-device-${id}".path;
                isReadOnly = true;
              };
            })
            deviceIds
        ))
      ];
    }))

    {
      # The renderer's s88-link-init service applies the cloned WAN MAC inside
      # the core container; the host only delivers the SOPS secret via the
      # bind mount.
      core.bindMounts."/run/secrets/cobalt-wan-mac" = {
        hostPath = config.sops.secrets."cobalt-wan-mac".path;
        isReadOnly = true;
      };

      # The core resolver's static upstream list (FS-525). The renderer's
      # dns-registered-upstream service reads it inside the container, so the
      # host only delivers the decrypted SOPS file.
      core.bindMounts."/run/secrets/cobalt-dns-upstreams" = {
        hostPath = config.sops.secrets."cobalt-dns-upstreams".path;
        isReadOnly = true;
      };
    }
  ];
}
