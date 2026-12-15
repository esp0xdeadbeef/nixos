{ lib }:

# FS-982 renderer-output producer boundary.
#
# The host profile must not run the semantic pipeline or read raw intent / CPM
# output (FS-982; URS 104). Bundle production (intent + inventory through
# compiler -> NFM -> CPM -> realization-model, validated against the pinned
# schema) is owned HERE, behind one named boundary. The host profile calls
# `realizeBundle` and imports the returned renderer output; it never names
# compiler, NFM, CPM, intent, or inventory as behavior.
#
# The intent/inventory PATHS are inputs to this producer (source selection,
# allowed). Everything past selection is this producer's responsibility.
#
# This boundary covers the inputs every host profile needs:
# - intent + inventory (inventory may be a plain attrset or a { hostName }-arg
#   function, matching the existing host profiles),
# - an optional control-plane transform (default identity),
# - the renderer-input assembly and the optional VM NIC platform binding.

let
  attrsOrEmpty = a: if builtins.isAttrs a then a else { };

  # Resolve the inventory the way the host profiles do: a function expects
  # { hostName }, a plain attrset is used as-is.
  realizeInventory =
    { inventoryInput, hostName }:
    if builtins.isFunction inventoryInput then
      inventoryInput { inherit hostName; }
    else
      inventoryInput;

  # Build the canonical realization bundle from intent + inventory.
  realizeBundle =
    { controlPlaneModelInput
    , networkRealizationModelInput
    , system
    , intentPath
    , inventory
    , hostName
    , rootLockIdentity
    , controlPlaneTransform ? cpm: cpm
    ,
    }:
    (realizeAll {
      inherit
        controlPlaneModelInput
        networkRealizationModelInput
        system
        intentPath
        inventory
        hostName
        rootLockIdentity
        controlPlaneTransform
        ;
    }).bundle;

  # As realizeBundle, but also returns the CPM output so a host profile can read
  # platform-neutral deployment facts (for example deploymentHosts) without
  # calling the CPM itself.
  realizeAll =
    { controlPlaneModelInput
    , networkRealizationModelInput
    , system
    , intentPath
    , inventory
    , hostName
    , rootLockIdentity
    , controlPlaneTransform ? cpm: cpm
    ,
    }:
    let
      resolvedInventory = realizeInventory { inventoryInput = inventory; inherit hostName; };
      cpmLib = controlPlaneModelInput.libBySystem.${system};
      # Pass the resolved inventory attrset straight to the CPM.  It used to be
      # serialised with `builtins.toFile` and passed as a store-path STRING; in
      # pure evaluation (nix flake check) that string crosses the flake boundary
      # into the CPM's `libBySystem` with its store context stripped, so
      # `readFile` resolved the bare `<hash>-inventory.json` relative to CWD and
      # failed with "path ... is not valid".  The CPM's `readValue` accepts a
      # plain attrset and returns it unchanged, so no serialisation is needed.
      # (`compileAndBuildFromPaths` still takes the *intent* by path, which is a
      # real Nix path and keeps its context.)
      cpmBuilt = cpmLib.compileAndBuildFromPaths {
        inputPath = intentPath;
        inventoryPath = resolvedInventory;
      };
      cpmForRenderer = controlPlaneTransform cpmBuilt;
      artifactDigest = builtins.hashString "sha256" (builtins.toJSON cpmForRenderer);
      controlPlaneArtifact = {
        kind = "network-control-plane-artifact";
        artifactIdentity = artifactDigest;
        inherit artifactDigest;
        control_plane_model = cpmForRenderer;
        authorityConflicts = [ ];
        provenance = {
          producer = "nixos/${hostName}";
          source = "network-control-plane-model";
        };
      };
      bundle = networkRealizationModelInput.lib.realize {
        input = controlPlaneArtifact;
        requestScope = {
          kind = "complete-artifact";
          identity = hostName;
        };
        inherit rootLockIdentity;
        producerRevision =
          networkRealizationModelInput.rev
            or networkRealizationModelInput.dirtyRev
            or "uncommitted";
      };
    in
    {
      inherit bundle;
      cpm = cpmForRenderer;
    };

  # VM NIC platform binding, built from the host profile's vmNics list. Kept
  # here (FS-982-SMS-130) so the host profile passes platform-binding material
  # to the producer instead of assembling it inline.
  # The host's deployment facts, as the inventory states them. Same object the CPM
  # publishes as `deploymentHosts`, which is what the platform binding's
  # `deployment.hosts` category is defined to mirror (network-realization-schema).
  deploymentHostsFrom =
    inventory:
    if builtins.isAttrs (inventory.deployment or null) && builtins.isAttrs (inventory.deployment.hosts or null) then
      inventory.deployment.hosts
    else
      { };

  vmNicsPlatformBinding =
    { hostName
    , vmNics
    , bundle
    , target ? "nixos"
    , # The host's own deployment facts (eth0's uplinks, the management VLAN).
      # Without them a container-hosted router has NO binding at all -- it has no VM
      # NICs -- and the renderer renders no uplink netdevs, which is exactly the
      # five assertions the router profiles fail:
      #
      #   s-router-nixos: runtime must define at least one VLAN netdev eth0.2 with
      #   vlanConfig.Id = 2; … a bridge netdev vlan2; … an eth0 network that attaches
      #   eth0.2 and disables DHCP; … an eth0.2 network enslaved into vlan2 with DHCP
      #   disabled; … the first matching vlan2 network with IPv4 DHCP.
      deploymentHosts ? { }
    }:
    if vmNics == [ ] && deploymentHosts == { } then
      null
    else
      let
        # AN ADAPTER NAME IS A REALIZATION FACT, AND THE HOST OWNS IT.
        #
        # The renderer used to compose these two names itself (`tap-${nicId}` for
        # the host tap, `vnic-${nicId}` for the QEMU netdev id) and to default the
        # device model to `virtio-net-pci`. A name that the binding does not state
        # is a name the renderer invented -- the realization layer is name-free for
        # exactly this reason. Both adapters are stated here, by the side that
        # creates them, and `model` is stated only when the VM declaration does:
        #
        #   hostAdapter      the tap device the host creates and enslaves
        #
        # The QEMU netdev `id=` is deliberately NOT a binding fact: it is a local
        # token inside one argument list, and making it a realization fact would
        # bake a QEMU-only concept into a contract the NixOS renderer (physical
        # interfaces, VRFs) must also satisfy.
        vmNicForBinding =
          nic:
          {
            inherit (nic) nicId;
            attachment = {
              kind = "bridge";
              name = nic.bridge;
            };
            hostAdapter = nic.hostAdapter or "tap-${nic.nicId}";
          }
          // lib.optionalAttrs (builtins.isString (nic.model or null)) {
            inherit (nic) model;
          }
          // lib.optionalAttrs (nic.vhost or false) {
            # vhost-net / multiqueue request. The renderer turns this into
            # -netdev tap,...,vhost=on,queues=N + -device ...,mq=on,vectors=N
            # because qemu rejects vhost/queues inside -nic and -netdev bridge.
            vhost = true;
          }
          // lib.optionalAttrs (builtins.isInt (nic.queues or null)) {
            inherit (nic) queues;
          }
          // lib.optionalAttrs (nic.mac or null != null) {
            mac = {
              sourceClass = "public";
              address = nic.mac;
            };
            stableMacRequired = true;
          };
        nics = builtins.map vmNicForBinding vmNics;
        bindingBase = {
          kind = "network-platform-binding-bundle";
          schemaRevision = "network-platform-binding/v1";
          bundleIdentity = bundle.bundleIdentity;
          inherit target;
          requestScope = bundle.requestScope;
          categories.deployment =
            lib.optionalAttrs (vmNics != [ ])
              {
                vmTargets.${hostName} = {
                  explicitNicSet = true;
                  expectedNicCount = builtins.length nics;
                  inherit nics;
                };
              }
            // lib.optionalAttrs (deploymentHosts != { }) {
              hosts = deploymentHosts;
            };
          provenance = {
            producer = "nixos/${hostName}";
            producerRevision = "local-working-tree";
          };
        };
        bindingIdentity = builtins.hashString "sha256" (builtins.toJSON bindingBase);
      in
      bindingBase
      // {
        inherit bindingIdentity;
        validation = {
          valid = true;
          artifactIdentity = bindingIdentity;
          schemaSetIdentity = bundle.validation.schemaSetIdentity;
        };
      };

  # Platform binding for a CONTAINER-hosted runtime target. The container set is
  # the renderer's own output, so the binding cannot name containers; it names
  # the host bridge per interface instead (inventory fact: which host bridge an
  # interface name attaches to). Same validated envelope as the VM binding, so
  # the renderer accepts it (FS-770-HDS-010).
  containerPlatformBinding =
    { hostName, bundle, interfaceBridges, deploymentHosts ? { }, target ? "nixos" }:
    let
      bindingBase = {
        kind = "network-platform-binding-bundle";
        schemaRevision = "network-platform-binding/v1";
        bundleIdentity = bundle.bundleIdentity;
        inherit target;
        requestScope = bundle.requestScope;
        categories.deployment =
          {
            containerTargets.${hostName} = { inherit interfaceBridges; };
          }
          // lib.optionalAttrs (deploymentHosts != { }) {
            hosts = deploymentHosts;
          };
        provenance = {
          producer = "nixos/${hostName}";
          producerRevision = "local-working-tree";
        };
      };
      bindingIdentity = builtins.hashString "sha256" (builtins.toJSON bindingBase);
    in
    bindingBase
    // {
      inherit bindingIdentity;
      validation = {
        valid = true;
        artifactIdentity = bindingIdentity;
        schemaSetIdentity = bundle.validation.schemaSetIdentity;
      };
    };

in
{
  inherit
    realizeAll
    realizeBundle
    realizeInventory
    deploymentHostsFrom
    vmNicsPlatformBinding
    containerPlatformBinding
    ;
}
