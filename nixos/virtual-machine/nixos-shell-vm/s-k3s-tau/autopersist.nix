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
      domains = "prod_domains";
      secret_key = "authentik_secret_key";
      postgres_password = "authentik_postgres_password";
      bootstrap_hash = "authentik_bootstrap_password_hash";
      oidc_client_secret = "authentik_admin_app_oidc_client_secret";
      api_token = "authentik_admin_app_api_token";
    };
    staging = {
      domains = "staging_domains";
      secret_key = "staging_authentik_secret_key";
      postgres_password = "staging_authentik_postgres_password";
      bootstrap_hash = "staging_authentik_bootstrap_password_hash";
      oidc_client_secret = "staging_authentik_admin_app_oidc_client_secret";
      api_token = "staging_authentik_admin_app_api_token";
    };
    testing = {
      domains = "testing_domains";
      secret_key = "testing_authentik_secret_key";
      postgres_password = "testing_authentik_postgres_password";
      bootstrap_hash = "testing_authentik_bootstrap_password_hash";
      oidc_client_secret = "testing_authentik_admin_app_oidc_client_secret";
      api_token = "testing_authentik_admin_app_api_token";
    };
  };
  envSecretKeys = lib.unique (
    lib.concatMap (spec: builtins.attrValues spec) (builtins.attrValues envSecretSpecs)
  );
  envSecretFiles = map (name: config.sops.secrets.${name}.path) envSecretKeys;
  envExports = lib.concatStringsSep "\n" (
    lib.mapAttrsToList
      (
        env: spec:
          let
            up = lib.toUpper env;
          in
          lib.concatStringsSep "\n" [
            "export ${up}_DOMAINS_FILE=${lib.escapeShellArg config.sops.secrets.${spec.domains}.path}"
            "export ${up}_AUTHENTIK_SECRET_KEY_FILE=${lib.escapeShellArg config.sops.secrets.${spec.secret_key}.path}"
            "export ${up}_AUTHENTIK_POSTGRES_PASSWORD_FILE=${lib.escapeShellArg config.sops.secrets.${spec.postgres_password}.path}"
            "export ${up}_AUTHENTIK_BOOTSTRAP_HASH_FILE=${lib.escapeShellArg config.sops.secrets.${spec.bootstrap_hash}.path}"
            "export ${up}_AUTHENTIK_OIDC_CLIENT_SECRET_FILE=${lib.escapeShellArg config.sops.secrets.${spec.oidc_client_secret}.path}"
            "export ${up}_AUTHENTIK_API_TOKEN_FILE=${lib.escapeShellArg config.sops.secrets.${spec.api_token}.path}"
          ]
      )
      envSecretSpecs
  );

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
  sops.secrets = lib.genAttrs envSecretKeys
    (_: {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "autopersist-sync.service" ];
    }) // {
    autopersist_deploy_key = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
      owner = "root";
      group = "root";
      mode = "0400";
      path = deployKeyPath;
    };
    "web_domains" = {
      sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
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
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "15min";
    };
    script = "${lib.getExe syncSource}";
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
