{ inputs
, lib
, relativeRepo
, modelSource
, selectorFile
, system
, controlPlaneModelInput ? inputs.network-control-plane-model
, networkRealizationModelInput ? inputs.network-realization-model
, controlPlaneTransform ? cpm: cpm
, nixosRendererInput ? inputs.network-renderer-nixos
, wireguardRendererInput
, hostName ? "s-router-neon-prod"
, inventoryFileName ? "inventory.nix"
, intentFileName ? "intent.nix"
, vmNics ? [ ]
,
}:

{ ... }:

let
  # Join with a PATH, not string interpolation: `"${modelSource}/..."` would
  # stringify the path, which copies it into the store and drops the store
  # context under pure evaluation (`nix flake check`).  `path + "/..."` keeps a
  # real path, which survives `import`/`readFile`.
  intentPath = modelSource + "/${intentFileName}";
  inventoryPath = modelSource + "/${inventoryFileName}";

  # FS-982: the host profile imports renderer output; bundle production lives
  # behind the producer boundary, not in the host profile. The inventory path
  # is passed as source selection; the producer resolves it (it may be a
  # { hostName }-arg function) and owns intent+inventory -> bundle.
  producer = import (relativeRepo.module "library/10-vms/nixos-shell-vm/renderer-pipeline-producer.nix") {
    inherit lib;
  };

  inventoryInput = import inventoryPath;
  inventory = producer.realizeInventory { inventoryInput = inventoryInput; inherit hostName; };

  canonicalBundle = producer.realizeBundle {
    inherit
      system
      intentPath
      hostName
      controlPlaneTransform
      ;
    inventory = inventoryInput;
    controlPlaneModelInput = controlPlaneModelInput;
    networkRealizationModelInput = networkRealizationModelInput;
    rootLockIdentity = builtins.hashString "sha256" (builtins.readFile ../../../../flake.lock);
  };

  rendererInput = {
    inherit hostName;
    bundle = canonicalBundle;
  };

  # FS-982-SMS-130: the VM NIC platform binding is produced by the same
  # boundary, not assembled inline in the host profile.
  # The deployment hosts carry the host's own uplink/bridge/transit facts
  # (inventory `deployment.hosts`). The prod network-* pins require them to
  # render eth0/eth1 and the trunk/VLAN bridge topology; without this the
  # binding has VM NICs only and the rendered host has no uplinks
  # (`uplinks: {}`, `transitBridges: {}`), leaving every tenant bridge
  # disconnected from the physical ports.
  deploymentHosts = producer.deploymentHostsFrom inventory;
  deploymentHostFacts = deploymentHosts.${hostName} or { };
  platformBinding = producer.vmNicsPlatformBinding {
    inherit hostName vmNics deploymentHosts;
    bundle = canonicalBundle;
  };

  render-nixos =
    nixosRendererInput.libBySystem.${system}.renderer.canonical.hostModule (
      rendererInput
      // {
        inherit lib selectorFile;
      }
      // lib.optionalAttrs (platformBinding != null) {
        inherit platformBinding;
      }
    );

  render-wireguard =
    wireguardRendererInput.libBySystem.${system}.renderer.canonical.hostModule (
      rendererInput
      // {
        inherit lib;
        inherit
          providerContracts
          wgInventory
          ;
      }
    );

  providerContracts =
    let
      entries = lib.concatMap
        (enterpriseName:
          let sites = inventory.controlPlane.sites.${enterpriseName} or { };
          in
          lib.concatMap
            (siteName:
              let overlays = sites.${siteName}.overlays or { };
              in
              lib.concatMap
                (overlayName:
                  let pc = overlays.${overlayName}.providerContract or null;
                  in
                  if pc == null then [ ] else [{ name = overlayName; value = pc; }])
                (builtins.attrNames overlays))
            (builtins.attrNames sites))
        (builtins.attrNames (inventory.controlPlane.sites or { }));
    in
    { wireguard = builtins.listToAttrs entries; };

  wgInventory =
    let
      entries = lib.concatMap
        (enterpriseName:
          let sites = inventory.controlPlane.sites.${enterpriseName} or { };
          in
          lib.concatMap
            (siteName:
              let overlays = sites.${siteName}.overlays or { };
              in
              lib.concatMap
                (overlayName:
                  let
                    pc = overlays.${overlayName}.providerContract or null;
                    vpn = if builtins.isAttrs pc && builtins.isAttrs (pc.interfaces or null) then pc.interfaces.vpn or null else null;
                  in
                  if vpn == null then [ ] else [{ name = overlayName; value = { interface = vpn; }; }])
                (builtins.attrNames overlays))
            (builtins.attrNames sites))
        (builtins.attrNames (inventory.controlPlane.sites or { }));
    in
    builtins.listToAttrs entries;

in
{
  imports = [
    render-nixos
    render-wireguard
  ];

  # Fail closed instead of silently rendering a router with no eth0/eth1 or
  # tenant transit bridges: the realization structural view reads uplinks and
  # transitBridges only from platformBinding deployment.hosts.
  assertions = [
    {
      assertion =
        builtins.isAttrs deploymentHostFacts
        && builtins.isAttrs (deploymentHostFacts.uplinks or null)
        && deploymentHostFacts.uplinks != { };
      message = "s-router-neon-prod: platform binding has no deployment.hosts.${hostName}.uplinks; refusing to render a router without uplink topology";
    }
  ];
}
