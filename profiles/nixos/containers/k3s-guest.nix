# Generic k3s control-plane guest profile.
#
# Per-VM shims pass the environment/side plus the VM root so the host-config
# import and shared workload modules resolve exactly as they did in the
# dedicated files. The profile owns the shared boot/sops/network/k3s wiring;
# the shims only select which trust-zone cluster and side this VM is.
{ environment, side, vmRoot }:
{ config
, inputs
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  isPreprod = environment == "preprod";
  isProd = environment == "prod";
  isTesting = environment == "testing";
  isSigma = side == "sigma";
  isTau = side == "tau";
  vmFile = rel: relativeRepo.sourceModule "nixos/virtual-machine/nixos-shell-vm/${rel}";
  listenPort = {
    preprod = { sigma = 4243; tau = 4242; };
    prod = { sigma = 4244; tau = 4245; };
    testing = { sigma = 4248; tau = 4249; };
  }.${environment}.${side};
  tlsSans = {
    preprod = { sigma = "100.66.0.22"; tau = "100.66.0.21"; };
    prod = { sigma = "100.67.0.23"; tau = "100.67.0.24"; };
    testing = { sigma = "100.68.0.21"; tau = "100.68.0.22"; };
  }.${environment}.${side};
  nebulaSopsFile = {
    preprod = { sigma = "secrets/s-k3s-sigma.yaml"; tau = "secrets/s-k3s-tau.yaml"; };
    prod = { sigma = "secrets/s-k3s-sigma-prod.yaml"; tau = "secrets/s-k3s-tau-prod.yaml"; };
    testing = { sigma = "secrets/s-k3s-sigma-testing.yaml"; tau = "secrets/s-k3s-tau-testing.yaml"; };
  }.${environment}.${side};
  tokenCluster = if isProd then "prod" else "testing";
  baseDomainSopsFile = {
    preprod = "secrets/k3s-cluster-staging.yaml";
    prod = "secrets/k3s-cluster-prod.yaml";
    testing = "secrets/k3s-cluster-testing.yaml";
  }.${environment};
  commonImports = [
    profiles.nixos.containers.k3s
    profiles.nixos.containers.k3s-contexts
    profiles.nixos.web.tax-share
    profiles.nixos.network.nebula-cluster
    (relativeRepo.module "library/10-vms/nixos-shell-vm/host-config")
  ];
  extraImports =
    if isPreprod then
      if isSigma then [
        profiles.nixos.ssh.authorized-keys-cleanup
        (vmFile "s-k3s-tau/autopersist.nix")
        (vmFile "s-k3s-tau/ingress.nix")
        (vmFile "s-k3s-tau/mail.nix")
      ] else [
        profiles.nixos.ssh.authorized-keys-cleanup
        inputs.sops-nix.nixosModules.sops
        (vmFile "s-k3s-tau/web.nix")
        (vmFile "s-k3s-tau/autopersist.nix")
        (vmFile "s-k3s-tau/acme-dns.nix")
        (vmFile "s-k3s-tau/pages.nix")
        (vmFile "s-k3s-tau/mail.nix")
        (vmFile "s-k3s-tau/ingress.nix")
      ]
    else if isProd then
      [
        profiles.nixos.containers.k3s-supply
        (vmFile "s-k3s-tau/mail.nix")
        (vmFile "s-k3s-web.nix")
      ]
      ++ (if isSigma then [
        (vmFile "s-k3s-tau/ingress.nix")
        (vmFile "s-k3s-sigma-prod/autopersist.nix")
        (vmFile "s-k3s-sigma-prod/home-page.nix")
      ] else [ ])
    else if isTesting then
      (if isSigma then [ (vmFile "s-k3s-tau/ingress.nix") ] else [ ])
    else [ ];
in
{
  imports = commonImports ++ extraImports;
  config = lib.mkMerge [
    {
      _module.args.vmRoot = vmRoot;

      assertions = [
        {
          assertion =
            lib.elem environment [ "preprod" "prod" "testing" ]
            && lib.elem side [ "sigma" "tau" ];
          message = "k3s-guest: invalid environment/side ${environment}/${side}";
        }
      ];

      boot.loader.grub.enable = lib.mkForce false;
      boot.loader.systemd-boot.enable = lib.mkForce false;
      sops.useSystemdActivation = true;

      systemd.network.networks."30-vlan2".networkConfig = {
        DHCP = lib.mkForce "no";
        IPv6AcceptRA = lib.mkForce "no";
        LinkLocalAddressing = lib.mkForce "no";
      };
      systemd.network.networks."30-vlan4".networkConfig = {
        DHCP = lib.mkForce "ipv4";
        IPv6AcceptRA = lib.mkForce "yes";
        LinkLocalAddressing = lib.mkForce "ipv6";
      };

      local.network.nebula-clusters.${environment} = {
        enable = true;
        inherit listenPort;
        sopsFile = relativeRepo.sourcePath nebulaSopsFile;
      };
      local.k3sContexts = {
        enable = true;
        environment = environment;
        site = "neon";
      };
      sops.secrets.k3s_context_base_domain = {
        sopsFile = relativeRepo.sourcePath baseDomainSopsFile;
        key = "domains";
        owner = "root";
        group = "root";
        mode = "0400";
      };
      systemd.services.k3s-context-runtime = {
        description = "Materialize context domain/backup/egress runtime files from SOPS";
        wantedBy = [ "k3s-context-manifests.service" ];
        before = [ "k3s-context-manifests.service" ];
        after = [ "sops-install-secrets.service" ];
        wants = [ "sops-install-secrets.service" ];
        unitConfig.RequiresMountsFor = "/persist";
        path = [ pkgs.python3 pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        script = ''
          set -euo pipefail
          python3 ${./materialize-context-runtime.py} \
            --base-domain-file ${lib.escapeShellArg config.sops.secrets.k3s_context_base_domain.path} \
            --out-dir /run/secrets \
            --contexts ${lib.escapeShellArg (lib.concatStringsSep "," config.local.k3sContexts.renderedSummary.contexts)}
        '';
      };
      systemd.services.k3s-context-manifests.after = [ "k3s-context-runtime.service" ];
      systemd.services.k3s-context-manifests.wants = [ "k3s-context-runtime.service" ];
    }
    (lib.optionalAttrs isPreprod {
      local.ssh.authorizedKeysCleanup.enable = true;
      sops.age.sshKeyPaths = [ "/persist/root/.ssh/id_ed25519" ];
      local.k3s = {
        enable = true;
        role = "server";
        etcdCluster = environment;
        tlsSans = [ tlsSans ];
      } // lib.optionalAttrs isTau { ingress.enable = true; };
    })
    (lib.optionalAttrs (!isPreprod) {
      sops.age.keyFile = "/persist/root/.config/sops/age/keys.txt";
      sops.age.sshKeyPaths = lib.mkForce [ ];

      systemd.services.generate-persist-ssh-host-keys = {
        description = "Generate the persistent SSH host key on first boot";
        wantedBy = [ "multi-user.target" ];
        before = [ "sshd.service" ];
        after = [ "persist.mount" ];
        unitConfig.RequiresMountsFor = "/persist";
        path = [ pkgs.openssh pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          set -euo pipefail
          install -d -m 0700 /persist/etc/ssh
          if [ ! -s /persist/etc/ssh/ssh_host_ed25519_key ]; then
            ssh-keygen -q -t ed25519 -N "" -f /persist/etc/ssh/ssh_host_ed25519_key
            chmod 0600 /persist/etc/ssh/ssh_host_ed25519_key
          fi
        '';
      };

      networking.firewall.trustedInterfaces = [ "nebula.${environment}" ];

      local.k3s = {
        enable = true;
        role = "server";
        tlsSans = [ tlsSans ];
        datastore = "external-etcd";
        etcdCluster = environment;
        ingress.enable = isSigma;
        tokenSecretFile = relativeRepo.sourcePath "secrets/k3s-${tokenCluster}-cluster.yaml";
        tokenSecretKey = "k3s/token";
        encryptionConfigSecretFile = relativeRepo.sourcePath "secrets/k3s-${tokenCluster}-cluster.yaml";
        encryptionConfigSecretKey = "k3s/encryption_config";
      } // lib.optionalAttrs isTau { storageNode = true; };

      system.stateVersion = "26.11";
    })
    (lib.optionalAttrs isProd {
      local.k3sSupply = {
        enable = true;
        environment = "prod";
        prodOffline = true;
        supplyLayer = "s-sigma";
        overlayBootstrapUdpPorts = [ profiles.nixos.network."nebula-clusters".prod.lighthousePort ];
      };
      services.k3s.nodeLabel = [
        "svccontroller.k3s.cattle.io/enablelb=true"
      ];
      # The business-context tax-document portal (ctx-business) is prod-only;
      # the share/PSK service shares its SOPS business domain/authority
      # material and is rendered into the same prod hosts.
      profiles.web.taxShare.enable = true;
    })
  ];
}
