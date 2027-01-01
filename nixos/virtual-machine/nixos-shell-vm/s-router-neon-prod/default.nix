{ inputs
, lib
, config
, pkgs
, profiles
, relativeRepo
, outputs
, ...
}:
let
  hostName = "s-router-neon-prod";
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
  vmNics = [
    {
      nicId = "lan-trunk";
      bridge = "vmbr4";
    }
    {
      nicId = "wan";
      bridge = "vmbr1";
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
  #   nix build .#nixosConfigurations.s-router-neon-prod.config.local.topology.output
  #
  # Interfaces are NOT declared here.  This guest's networking is rendered by
  # the network-* pipeline into systemd-networkd units, and nix-topology's
  # systemd-network extractor derives the interface graph from those units --
  # the same source of truth the guest actually runs.  Hand-listing VLANs or
  # bridges here would be a second copy that drifts from the renderer.
  #
  # Only the node identity and its role are stated (Neon site router (production) -- KVM guest).
  local.topology = {
    enable = true;
    hardwareInfo = "Neon site router (production) -- KVM guest";
  };

  local.users.deadbeefSops.enable = false;

  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;

  imports = [
    outputs.nixosModules.containerNetworkDefaults
    profiles.nixos.topology.default

    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config-routers-without-network")
    (modelSource + "/runtime-secrets.nix")

    (import ./renderers.nix {
      inherit
        inputs
        relativeRepo
        lib
        modelSource
        ;

      hostName = hostName;
      # s-router-neon-prod is an inert copy of the pinned production render
      # of the neon site: it consumes the -prod network-* inputs in flake.lock
      # for stability, while s-router-neon-new tracks the same model against
      # main for testing.
      controlPlaneModelInput = inputs.network-control-plane-model-neon-prod;
      networkRealizationModelInput = inputs.network-realization-model-neon-prod;
      nixosRendererInput = inputs.network-renderer-nixos-neon-prod;
      wireguardRendererInput = inputs.network-renderer-wireguard-neon-prod;
      intentFileName = "intent-neon.nix";
      inventoryFileName = "inventory-neon.nix";
      inherit vmNics;
      system = "x86_64-linux";
      selectorFile = "nixos/virtual-machine/nixos-shell-vm/s-router-neon-prod/default.nix";
    })
  ];

  system.stateVersion = lib.mkForce "26.05";

  # sops-nix runs during initrd activation, before impermanence mounts the
  # persisted /root/.config/sops/age directory in stage 2.  Point it at the
  # backing file on /persist directly; the host-provided SSH key path remains
  # as a fallback for guests that have one provisioned.
  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";

  # Per-device protected DHCP reservations (MACs). Encrypted to l-esp and
  # s-router-neon-prod; bound into the access containers so kea can serve the
  # static vlan2 leases without the legacy full-lease JSON exports.
  sops.secrets =
    lib.listToAttrs
      (
        map
          (id: {
            name = "prod-device-${id}";
            value = {
              sopsFile = "${deviceSopsDir}/${id}.sops.yaml";
              key = "mac";
              format = "yaml";
              path = "/run/secrets/devices/${id}";
            };
          })
          deviceIds
      )
    // {
      "neon-prod-lan-trunk-mac" = {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-neon-prod-vm-macs.yaml";
        key = "lan-trunk";
        format = "yaml";
        path = "/run/secrets/neon-prod-lan-trunk-mac";
      };

      "neon-prod-wan-mac" = {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-neon-prod-vm-macs.yaml";
        key = "wan";
        format = "yaml";
        path = "/run/secrets/neon-prod-wan-mac";
      };
    };

  containers.access-vlan2.bindMounts = lib.listToAttrs (
    map
      (id: {
        name = "/run/secrets/devices/${id}";
        value = {
          hostPath = config.sops.secrets."prod-device-${id}".path;
          isReadOnly = true;
        };
      })
      deviceIds
  );

  containers.access-vlan3.bindMounts = lib.listToAttrs (
    map
      (id: {
        name = "/run/secrets/devices/${id}";
        value = {
          hostPath = config.sops.secrets."prod-device-${id}".path;
          isReadOnly = true;
        };
      })
      deviceIds
  );

  # The QEMU NICs receive random MACs; the stable per-NIC identities live in
  # SOPS and are applied before networkd creates the trunk/WAN bridges so the
  # bridge and VLAN interfaces inherit them.
  systemd.services.s-router-neon-prod-vm-nic-macs = {
    description = "Apply SOPS-backed VM NIC MACs before networkd";
    wantedBy = [ "systemd-networkd.service" ];
    before = [ "systemd-networkd.service" ];
    requires = [ "sops-nix.service" ];
    after = [ "sops-nix.service" ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      ${pkgs.iproute2}/bin/ip link set dev eth0 address "$(cat /run/secrets/neon-prod-lan-trunk-mac)"
      ${pkgs.iproute2}/bin/ip link set dev eth1 address "$(cat /run/secrets/neon-prod-wan-mac)"
    '';
  };
}
