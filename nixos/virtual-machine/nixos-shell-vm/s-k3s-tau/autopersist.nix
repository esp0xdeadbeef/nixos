# Runtime deployment for the hosted autonomous-pentesting service.
#
# The service repository is private, so it is not a Nix flake input: that would
# make every host fetch it anonymously during evaluation. Like the www service
# on s-gamma, this host clones/updates the repository at runtime with the
# SOPS-supplied read-only GitHub deploy key, then runs the deployment logic
# owned by the checkout (`deploy/sync-runtime.sh`). Authentik, its blueprint,
# the admin-app image/manifests, and the runtime secrets stay in that
# repository.
{ config, lib, pkgs, relativeRepo, ... }:
let
  sourceRoot = "/persist/srv/autopersist/checkouts";
  stateRoot = "/persist/srv/autopersist/state";
  deployKeyPath = "/run/secrets/autopersist-deploy-key";
  repoUrl = "git@github.com:esp0xdeadbeef/autonomous-pentesting-service.git";
  manifestDir = "/var/lib/rancher/k3s/server/manifests";

  # Each environment deploys from its own branch of the service repository.
  # Promote a tested commit by moving the target branch forward.
  envBranches = {
    prod = "prod";
    staging = "staging";
    testing = "main";
  };
  envOrder = [
    "prod"
    "staging"
    "testing"
  ];
  envBranchAssignments = lib.concatStringsSep "\n" (
    map (env: "        [${env}]=${lib.escapeShellArg envBranches.${env}}") envOrder
  );
  envOrderString = lib.concatStringsSep " " envOrder;

  envSecretSpecs = {
    prod = {
      sopsFile = "secrets/k3s-cluster-prod.yaml";
      domains = { name = "prod_domains"; key = "domains"; };
      secret_key = { name = "authentik_secret_key"; key = "authentik/secret_key"; };
      postgres_password = { name = "authentik_postgres_password"; key = "authentik/postgres_password"; };
      bootstrap_hash = { name = "authentik_bootstrap_password_hash"; key = "authentik/bootstrap_password_hash"; };
      oidc_client_secret = { name = "authentik_admin_app_oidc_client_secret"; key = "authentik/admin_app_oidc_client_secret"; };
      api_token = { name = "authentik_admin_app_api_token"; key = "authentik/admin_app_api_token"; };
    };
    staging = {
      sopsFile = "secrets/k3s-cluster-staging.yaml";
      domains = { name = "staging_domains"; key = "domains"; };
      secret_key = { name = "staging_authentik_secret_key"; key = "authentik/secret_key"; };
      postgres_password = { name = "staging_authentik_postgres_password"; key = "authentik/postgres_password"; };
      bootstrap_hash = { name = "staging_authentik_bootstrap_password_hash"; key = "authentik/bootstrap_password_hash"; };
      oidc_client_secret = { name = "staging_authentik_admin_app_oidc_client_secret"; key = "authentik/admin_app_oidc_client_secret"; };
      api_token = { name = "staging_authentik_admin_app_api_token"; key = "authentik/admin_app_api_token"; };
    };
    testing = {
      sopsFile = "secrets/k3s-cluster-testing.yaml";
      domains = { name = "testing_domains"; key = "domains"; };
      secret_key = { name = "testing_authentik_secret_key"; key = "authentik/secret_key"; };
      postgres_password = { name = "testing_authentik_postgres_password"; key = "authentik/postgres_password"; };
      bootstrap_hash = { name = "testing_authentik_bootstrap_password_hash"; key = "authentik/bootstrap_password_hash"; };
      oidc_client_secret = { name = "testing_authentik_admin_app_oidc_client_secret"; key = "authentik/admin_app_oidc_client_secret"; };
      api_token = { name = "testing_authentik_admin_app_api_token"; key = "authentik/admin_app_api_token"; };
    };
  };
  envSecretFields = [
    "domains"
    "secret_key"
    "postgres_password"
    "bootstrap_hash"
    "oidc_client_secret"
    "api_token"
  ];
  envSecretDecls = lib.concatMap
    (
      env:
      let
        spec = envSecretSpecs.${env};
      in
      map (field: spec.${field} // { inherit (spec) sopsFile; }) envSecretFields
    )
    envOrder;
  envSecretFiles = map (decl: config.sops.secrets.${decl.name}.path) envSecretDecls
    ++ [
    config.sops.secrets.testing_providers_file.path
    config.sops.secrets.autopersist_provisioner_token.path
    config.sops.secrets.autopersist_registry_service_password.path
    config.sops.secrets.autopersist_registry_service_htpasswd.path
  ];
  envExports = lib.concatStringsSep "\n" (
    lib.mapAttrsToList
      (
        env: spec:
          let
            up = lib.toUpper env;
          in
          lib.concatStringsSep "\n" ([ ]
            ++ [
            "export ${up}_DOMAINS_FILE=${lib.escapeShellArg config.sops.secrets.${spec.domains.name}.path}"
            "export ${up}_AUTHENTIK_SECRET_KEY_FILE=${lib.escapeShellArg config.sops.secrets.${spec.secret_key.name}.path}"
            "export ${up}_AUTHENTIK_POSTGRES_PASSWORD_FILE=${lib.escapeShellArg config.sops.secrets.${spec.postgres_password.name}.path}"
            "export ${up}_AUTHENTIK_BOOTSTRAP_HASH_FILE=${lib.escapeShellArg config.sops.secrets.${spec.bootstrap_hash.name}.path}"
            "export ${up}_AUTHENTIK_OIDC_CLIENT_SECRET_FILE=${lib.escapeShellArg config.sops.secrets.${spec.oidc_client_secret.name}.path}"
            "export ${up}_AUTHENTIK_API_TOKEN_FILE=${lib.escapeShellArg config.sops.secrets.${spec.api_token.name}.path}"
          ]
            ++ lib.optional (env == "testing") "export TESTING_PROVIDERS_FILE=${lib.escapeShellArg config.sops.secrets.testing_providers_file.path}"
          )
      )
      envSecretSpecs
  );
  meshIp = if config.networking.hostName == "s-k3s-sigma" then "100.66.0.22" else "100.66.0.21";

  waitForReadableFiles = label: paths: ''
    for path in ${lib.concatMapStringsSep " " lib.escapeShellArg paths}; do
      until [ -r "$path" ]; do
        echo "${label}: waiting for readable file: $path" >&2
        sleep 1
      done
    done
  '';

  syncSource = pkgs.writeShellApplication {
    name = "autopersist-sync-source";
    runtimeInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gitMinimal
      pkgs.gnugrep
      pkgs.gnused
      pkgs.k3s
      pkgs.nix
      pkgs.openssh
      pkgs.skopeo
      pkgs.systemd
    ];
    text = ''
            set -euo pipefail

            repo_url=${lib.escapeShellArg repoUrl}
            deploy_key=${lib.escapeShellArg deployKeyPath}
            source_root=${lib.escapeShellArg sourceRoot}
            state_root=${lib.escapeShellArg stateRoot}
            manifest_dir=${lib.escapeShellArg manifestDir}
            known_hosts="/persist/srv/autopersist/known_hosts"

            declare -A env_branches=(
      ${envBranchAssignments}
            )

            has_source_checkout() {
              local src="$1"
              [ -d "$src/.git" ] \
                && [ -f "$src/deploy/sync-runtime.sh" ] \
                && git -C "$src" rev-parse --verify HEAD >/dev/null 2>&1
            }

            update_checkout() {
              local env="$1" branch="$2" src tmp
              src="$source_root/$env"
              install -d -m 0755 -o root -g root "$source_root"
              if [ -d "$src/.git" ]; then
                if git -C "$src" remote set-url origin "$repo_url" \
                  && git -C "$src" fetch --depth=1 origin "refs/heads/$branch" \
                  && git -C "$src" checkout -B "$branch" FETCH_HEAD \
                  && git -C "$src" reset --hard FETCH_HEAD \
                  && git -C "$src" clean -fdx; then
                  return 0
                fi
              else
                tmp="$(mktemp -d "$source_root/.checkout.XXXXXX")"
                if git clone --depth=1 --branch "$branch" "$repo_url" "$tmp/repo"; then
                  rm -rf "$src"
                  mv "$tmp/repo" "$src"
                  rm -rf "$tmp"
                  return 0
                fi
                rm -rf "$tmp"
              fi
              if has_source_checkout "$src"; then
                echo "autopersist: remote update failed for $env; using existing checkout for branch $branch" >&2
                return 0
              fi
              echo "autopersist: clone failed for $env and no existing checkout is available" >&2
              return 1
            }

            deploy_environment() {
              local env="$1" branch src init_script
              branch="''${env_branches[$env]:-}"
              if [ -z "$branch" ]; then
                echo "autopersist: no branch configured for environment: $env" >&2
                return 1
              fi
              update_checkout "$env" "$branch" || return 1
              src="$source_root/$env"
              if ! has_source_checkout "$src"; then
                echo "autopersist: checkout for $env is not usable: $src" >&2
                return 1
              fi
              init_script="$src/deploy/sync-runtime.sh"
              if [ ! -x "$init_script" ]; then
                echo "autopersist: deployment script is not executable: $init_script" >&2
                return 1
              fi
              echo "autopersist: deploying $env from branch $branch at $(git -C "$src" rev-parse HEAD)" >&2
              export HOME=/root
              export MANIFEST_DIR="$manifest_dir"
              export AUTOPERSIST_STATE_DIR="$state_root/$env"
              export AUTOPERSIST_ENVIRONMENTS="$env"
              export AUTOPERSIST_PROVISIONER_TOKEN_FILE=${lib.escapeShellArg config.sops.secrets.autopersist_provisioner_token.path}
              export AUTOPERSIST_PROVISIONER_URLS="http://100.66.0.21:8790 http://100.66.0.22:8790"
              export AUTOPERSIST_REGISTRY_SERVICE_USER="service"
              export AUTOPERSIST_REGISTRY_SERVICE_PASSWORD_FILE=${lib.escapeShellArg config.sops.secrets.autopersist_registry_service_password.path}
              export AUTOPERSIST_REGISTRY_SERVICE_HTPASSWD_FILE=${lib.escapeShellArg config.sops.secrets.autopersist_registry_service_htpasswd.path}
              ${envExports}
              ${pkgs.bash}/bin/bash "$init_script"
            }

            if [ ! -s "$deploy_key" ]; then
              echo "autopersist: missing GitHub deploy key: $deploy_key" >&2
              exit 1
            fi

            install -d -m 0755 -o root -g root "$source_root" "$state_root"
            touch "$known_hosts"
            chmod 0600 "$known_hosts"
            export GIT_SSH_COMMAND="ssh -i $deploy_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$known_hosts"
            export GIT_TERMINAL_PROMPT=0

            rc=0
            for env in ${envOrderString}; do
              if ! deploy_environment "$env"; then
                echo "autopersist: deployment failed for $env" >&2
                rc=1
              fi
            done
            exit "$rc"
    '';
  };
in
{
  # Containerd on the k3s nodes mirrors the public registry hostnames to the
  # in-cluster registry Service by DNS name. K3s's embedded CoreDNS listens on
  # the fixed cluster DNS service address 10.43.0.10; route only cluster
  # service domains there so LAN/Internet DNS stays on the DHCP interfaces.
  services.resolved.settings.Resolve = {
    DNS = [ "10.43.0.10" ];
    Domains = [ "~svc.cluster.local" "~cluster.local" ];
  };

  # The admin-app image is built by the physical host into the host Nix store,
  # which is already mounted read-only into this guest (/nix/.ro-store). Keep
  # the guest's writable overlay off tmpfs: runtime target builds still happen
  # inside the guest and the 20 GiB RAM-backed store filled up. The root disk is
  # an ephemeral qcow2 on the host, recreated per boot, so 64 GiB gives build
  # outputs room without touching the backed-up /persist share.
  virtualisation.writableStoreUseTmpfs = false;
  virtualisation.diskSize = lib.mkForce (64 * 1024);

  sops.secrets = lib.listToAttrs
    (
      map
        (
          decl: {
            name = decl.name;
            value = {
              sopsFile = relativeRepo.sourcePath decl.sopsFile;
              key = decl.key;
              owner = "root";
              group = "root";
              mode = "0400";
              restartUnits = [ "autopersist-sync.service" ];
            };
          }
        )
        envSecretDecls
    ) // {
    autopersist_deploy_key = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "autopersist/deploy_key";
      owner = "root";
      group = "root";
      mode = "0400";
      path = deployKeyPath;
    };
    artex_deploy_key = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "artex/deploy_key";
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/artex-deploy-key";
      restartUnits = [ "autopersist-provisioner.service" ];
    };
    autopersist_provisioner_token = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "autopersist/provisioner_token";
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/autopersist-provisioner-token";
      restartUnits = [
        "autopersist-provisioner.service"
        "autopersist-sync.service"
      ];
    };
    autopersist_registry_service_password = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "autopersist/registry_service_password";
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/autopersist-registry-service-password";
      restartUnits = [ "autopersist-sync.service" ];
    };
    autopersist_registry_service_htpasswd = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "autopersist/registry_service_htpasswd";
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/autopersist-registry-service-htpasswd";
      restartUnits = [ "autopersist-sync.service" ];
    };
    testing_providers_file = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-autopersist-providers-testing.json";
      key = "";
      format = "json";
      owner = "root";
      group = "root";
      mode = "0400";
      path = "/run/secrets/autopersist-providers-testing.json";
      restartUnits = [
        "autopersist-sync.service"
      ];
    };
    "web_domains" = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      key = "domains/web";
      restartUnits = [
        "public-site-ingress.service"
        "autopersist-sync.service"
      ];
    };
  };

  systemd.tmpfiles.rules = [
    "d /persist/srv 0755 root root -"
    "d /persist/srv/autopersist 0755 root root -"
    "d ${sourceRoot} 0755 root root -"
    "d ${stateRoot} 0755 root root -"
    "d /persist/srv/autopersist/runtime 0755 root root -"
    "d /persist/srv/autopersist/provisioner-work 0700 root root -"
    "d /persist/srv/autopersist/provisioner-work/tmp 0700 root root -"
    "d /persist/srv/autopersist/provisioner-home 0700 root root -"
  ];

  # The old services.k3s.images symlink and the Nix-generated manifest symlinks
  # may survive on the persistent k3s directory after the move to runtime
  # deployment. Remove the symlinks before k3s starts so it neither reimports
  # the old admin image nor tries to read deleted store paths; the runtime sync
  # writes regular files in their place.
  systemd.services.k3s.preStart = lib.mkAfter ''
    rm -f /var/lib/rancher/k3s/agent/images/nixos
    for manifest in authentik.yaml admin-app.yaml; do
      if [ -L "/var/lib/rancher/k3s/server/manifests/$manifest" ]; then
        rm -f "/var/lib/rancher/k3s/server/manifests/$manifest"
      fi
    done
    # Render containerd mirrors from each environment's SOPS domain list. The
    # public registry hostnames are secret document values, so they are not
    # embedded in the Nix store. The mirror endpoint is the registry Service's
    # DNS name resolved through CoreDNS, independent of its ClusterIP.
    install -d -m 0755 /etc/rancher/k3s
    {
      echo 'mirrors:'
      for spec in \
        ${lib.escapeShellArg "admin:${config.sops.secrets.prod_domains.path}"} \
        ${lib.escapeShellArg "staging-admin:${config.sops.secrets.staging_domains.path}"} \
        ${lib.escapeShellArg "testing-admin:${config.sops.secrets.testing_domains.path}"}; do
        namespace="''${spec%%:*}"
        domain_file="''${spec#*:}"
        [ -r "$domain_file" ] || continue
        domain=$(sed -n '/[^[:space:]]/ { s/[[:space:]]//g; p; q; }' "$domain_file")
        [ -n "$domain" ] || continue
        printf '  registry.%s:\n    endpoint:\n      - http://autopersist-registry.%s.svc.cluster.local:5000\n' "$domain" "$namespace"
      done
    } > /etc/rancher/k3s/registries.yaml
  '';

  systemd.services.autopersist-sync = {
    description = "Sync autonomous-pentesting-service and deploy Authentik/admin-app";
    after = [
      "network-online.target"
      "sops-install-secrets.service"
      "k3s.service"
    ];
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    preStart = waitForReadableFiles "autopersist sync" (
      [ deployKeyPath ] ++ envSecretFiles
    );
    environment.AUTOPERSIST_ADMIN_IMAGE_SOURCE = "host-store";
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "15min";
    };
    script = "${lib.getExe syncSource}";
  };

  systemd.services.autopersist-provisioner = {
    description = "Autopersist hosting provisioner and SSH unlock service";
    after = [
      "network-online.target"
      "sops-install-secrets.service"
    ];
    wants = [ "network-online.target" "sops-install-secrets.service" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.python3
      pkgs.openssh
      pkgs.nixos-anywhere
      pkgs.nixos-rebuild
      pkgs.nix
      pkgs.hcloud
      pkgs.gitMinimal
      pkgs.gnutar
      pkgs.gzip
      pkgs.coreutils
      pkgs.bash
      pkgs.cacert
      pkgs.jq
      pkgs.curl
    ];
    preStart = waitForReadableFiles "autopersist provisioner" [
      config.sops.secrets.autopersist_provisioner_token.path
      config.sops.secrets.artex_deploy_key.path
    ];
    unitConfig.ConditionPathExists = "/persist/srv/autopersist/runtime/provisioner.py";
    environment = {
      HOME = "/persist/srv/autopersist/provisioner-home";
      TMPDIR = "/persist/srv/autopersist/provisioner-work/tmp";
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      NIX_CONFIG = "experimental-features = nix-command flakes\n";
      AUTOPERSIST_PROVISIONER_LISTEN_HOST = meshIp;
      AUTOPERSIST_PROVISIONER_LISTEN_PORT = "8790";
      AUTOPERSIST_PROVISIONER_TOKEN_FILE = config.sops.secrets.autopersist_provisioner_token.path;
      AUTOPERSIST_PROVISIONER_WORK_DIR = "/persist/srv/autopersist/provisioner-work";
      AUTOPERSIST_ARTEX_DEPLOY_KEY_FILE = config.sops.secrets.artex_deploy_key.path;
      AUTOPERSIST_ARTEX_REPO_URL = "git@github.com:esp0xdeadbeef/ARTEX.git";
      AUTOPERSIST_ARTEX_COMMIT = "e7cd9853cfc13092f7f2ce0f11830bb70baab6af";
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.python3}/bin/python3 /persist/srv/autopersist/runtime/provisioner.py";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = false;
      ProtectHome = true;
      PrivateTmp = true;
      NoNewPrivileges = false;
    };
  };

  systemd.timers.autopersist-sync = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "5min";
      AccuracySec = "1min";
      Persistent = true;
    };
  };
}
