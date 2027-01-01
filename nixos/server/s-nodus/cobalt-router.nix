{ config, lib, inputs, relativeRepo, ... }:

# Production cobalt router realized as host containers on s-nodus.
#
# The container set, interfaces, addresses, routes, firewall, DNS and overlays
# are rendered from the production model (prod-network/prod intent+inventory)
# through the pinned -prod network-* inputs in flake.nix. No QEMU/nixos-shell
# VM envelope remains; the host itself is the deployment target.
let
  cobaltDeviceIds = lib.attrNames (
    import (relativeRepo.sourceModule "prod-network/prod/cobalt-reservations.nix")
  );
in
{
  _module.args.sRouterProdProfile = {
    modelSource = relativeRepo.sourceModule "prod-network/prod";
    labSelector = null;
    productionSelector = "s-nodus";
  };

  imports = [
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config-routers-without-network/router-capture.nix")

    (import (relativeRepo.module "library/10-vms/nixos-shell-vm/cobalt-router-renderers.nix") {
      inherit inputs lib relativeRepo;
      controlPlaneModelInput = inputs.network-control-plane-model-cobalt-prod;
      networkRealizationModelInput = inputs.network-realization-model-cobalt-prod;
      nixosRendererInput = inputs.network-renderer-nixos-cobalt-prod;
      nebulaRendererInput = inputs.network-renderer-nebula-cobalt-prod;
      wireguardRendererInput = inputs.network-renderer-wireguard-cobalt-prod;
      system = "aarch64-linux";
      vmNics = [ ];
      hostName = "s-nodus";
      modelSource = relativeRepo.sourceModule "prod-network/prod";
      selectorFile = "nixos/server/s-nodus/cobalt-router.nix";
      intentFileName = "intent-cobalt.nix";
      inventoryFileName = "inventory-cobalt.nix";
    })
  ];

  # Rendered containers bind-mount /run/secrets/devices. sops-nix only creates
  # directories it has secrets for, so declare the mount point once sops is up
  # and before any container starts.
  systemd.services.s-nodus-secret-dirs = {
    description = "Provide the secret mount points the rendered containers bind";
    after = [ "sops-install-secrets.service" ];
    before = [ "container@.service" ];
    wants = [ "sops-install-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      mkdir -p /run/secrets/devices
      chmod 0750 /run/secrets/devices
    '';
  };

  # Cobalt site secrets materialized on the host for the rendered containers
  # and the on-host Wi-Fi AP. Values come from SOPS; paths are platform bind
  # points declared below.
  sops.secrets =
    lib.genAttrs
      [
        "nebula-profile-core-vpn-garnet-cobalt-ca-crt"
        "nebula-profile-core-vpn-garnet-cobalt-crt"
        "nebula-profile-core-vpn-garnet-cobalt-key"
        "garnet-lighthouse-endpoint4"
      ]
      (_: {
        sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-garnet.yaml";
        format = "yaml";
      })
    // (
      let
        deviceSopsDir = relativeRepo.sourcePath "prod-network/testing/secrets/devices";
      in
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
          cobaltDeviceIds
      ))
      // (lib.listToAttrs (
        builtins.concatMap
          (name:
            map
              (entry: {
                name = "cobalt-${name}-${entry.path}";
                value = {
                  sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-vpn-${name}-fields.yaml";
                  key = entry.field;
                  path = "/run/secrets/${name}-${entry.path}";
                };
              })
              [
                { field = "privateKey"; path = "private-key"; }
                { field = "endpoint"; path = "endpoint"; }
                { field = "presharedKey"; path = "preshared-key"; }
                { field = "publicKey"; path = "public-key"; }
                { field = "address"; path = "address"; }
                { field = "dns"; path = "dns"; }
              ])
          [ "onyx" "opal" ]
      ))
      // {
        "cobalt-wan-mac" = {
          sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-wan-mac.yaml";
          key = "mac";
          format = "yaml";
          path = "/run/secrets/cobalt-wan-mac";
        };

        # The rendered core resolver reads the provider upstream list at
        # /run/secrets/isp-dns; the SOPS file is materialized under its own
        # name and bound at the model's path.
        "cobalt-dns-upstreams" = {
          sopsFile = relativeRepo.sourcePath "secrets/s-router-cobalt-dns-upstreams.yaml";
          key = "upstreams";
          format = "yaml";
          path = "/run/secrets/cobalt-dns-upstreams";
        };
      }
    );

  containers = lib.mkMerge [
    {
      core.bindMounts."/run/secrets/cobalt-wan-mac" = {
        hostPath = config.sops.secrets."cobalt-wan-mac".path;
        isReadOnly = true;
      };
      core.bindMounts."/run/secrets/isp-dns" = {
        hostPath = config.sops.secrets."cobalt-dns-upstreams".path;
        isReadOnly = true;
      };
    }
    (lib.genAttrs [ "access-clients" "access-iot" ] (name: {
      bindMounts = lib.listToAttrs (
        map
          (id: {
            name = "/run/secrets/devices/${id}";
            value = {
              hostPath = config.sops.secrets."cobalt-device-${id}".path;
              isReadOnly = true;
            };
          })
          cobaltDeviceIds
      );
    }))
  ];

  local.routerCapture.enable = true;

  local.sNodusWanAnchor = {
    enable = true;
    bridge = "br-cobalt-wan";
    container = "core";
    interface = "wan";
  };
}
