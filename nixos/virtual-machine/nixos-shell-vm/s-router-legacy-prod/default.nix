{ inputs
, lib
, config
, pkgs
, relativeRepo
, outputs
, ...
}:
let
  hostName = "s-router-legacy-prod";
  modelSource = relativeRepo.sourceModule "prod-network/current";
  # Eval-time directory listing (readDir): needs a real path (sourceModule).
  deviceDir = relativeRepo.sourceModule "prod-network/current/secrets/devices";
  # Build-time sops inputs: keep the fileset snapshot (sourcePath) so the
  # generated sops manifest records the same store paths as before.
  deviceSopsDir = relativeRepo.sourcePath "prod-network/current/secrets/devices";
  deviceIds =
    map
      (name: lib.removeSuffix ".sops.yaml" name)
      (builtins.filter
        (name: lib.hasSuffix ".sops.yaml" name)
        (builtins.attrNames (builtins.readDir deviceDir)));
  qemuNetworkingOptions = [
    "-nic none"
    "-nic bridge,br=vmbr4,mac=52:54:00:12:34:56,model=virtio-net-pci"
    "-nic bridge,br=vmbr1,mac=52:54:00:12:34:57,model=virtio-net-pci"
  ];
in
{
  _module.args.sRouterProdProfile = {
    inherit modelSource;
    labSelector = null;
    productionSelector = hostName;
  };

  networking.hostName = lib.mkForce hostName;

  local.users.deadbeefSops.enable = false;

  users.users.deadbeef = {
    isNormalUser = true;
    hashedPassword = "!";
    shell = pkgs.zsh;
  };
  programs.zsh.enable = true;

  imports = [
    outputs.nixosModules.containerNetworkDefaults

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
      # s-router-legacy-prod is the previous pinned production render of the
      # neon site (prod-network/current): it consumes the -legacy-prod
      # network-* inputs in flake.lock.
      controlPlaneModelInput = inputs.network-control-plane-model-legacy-prod;
      networkRealizationModelInput = inputs.network-realization-model-legacy-prod;
      nixosRendererInput = inputs.network-renderer-nixos-legacy-prod;
      wireguardRendererInput = inputs.network-renderer-wireguard-legacy-prod;
      intentFileName = "intent-neon.nix";
      inventoryFileName = "inventory-neon.nix";
      system = "x86_64-linux";
      selectorFile = "nixos/virtual-machine/nixos-shell-vm/s-router-legacy-prod/default.nix";
    })
  ];

  system.stateVersion = lib.mkForce "26.05";

  # sops-nix runs during initrd activation, before impermanence mounts the
  # persisted /root/.config/sops/age directory in stage 2.  Point it at the
  # backing file on /persist directly; the host-provided SSH key path remains
  # as a fallback for guests that have one provisioned.
  sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";

  # Per-device protected DHCP reservations (MACs). Encrypted to l-esp and
  # s-router-legacy-prod; bound into the access containers so kea can serve
  # the static vlan2 leases without the legacy full-lease JSON exports.
  sops.secrets = lib.listToAttrs (
    map
      (id: {
        name = "legacy-device-${id}";
        value = {
          sopsFile = "${deviceSopsDir}/${id}.sops.yaml";
          key = "mac";
          format = "yaml";
          path = "/run/secrets/devices/${id}";
        };
      })
      deviceIds
  );

  containers.access-vlan2.bindMounts = lib.listToAttrs (
    map
      (id: {
        name = "/run/secrets/devices/${id}";
        value = {
          hostPath = config.sops.secrets."legacy-device-${id}".path;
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
          hostPath = config.sops.secrets."legacy-device-${id}".path;
          isReadOnly = true;
        };
      })
      deviceIds
  );

  virtualisation.qemu.networkingOptions = lib.mkForce qemuNetworkingOptions;
}
