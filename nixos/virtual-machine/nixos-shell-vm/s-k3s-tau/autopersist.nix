# Runtime deployment for the hosted autonomous-pentesting service.
#
# The service repository is private, so it is not a Nix flake input: that would
# make every host fetch it anonymously during evaluation. Like the www service
# on s-gamma, this host clones/updates the repository at runtime with the
# SOPS-supplied GitHub token, then runs the deployment logic owned by the
# checkout (`deploy/sync-runtime.sh`). Authentik, its blueprint, the admin-app
# image/manifests, and the runtime secrets stay in that repository.
{ config, lib, pkgs, relativeRepo, ... }:
let
  sourceDir = "/persist/srv/autopersist/source";
  stateDir = "/persist/srv/autopersist/state";
  deployKeyPath = "/run/secrets/autopersist-deploy-key";
  repoUrl = "git@github.com:esp0xdeadbeef/autonomous-pentesting-service.git";
  repoBranch = "main";
  manifestDir = "/var/lib/rancher/k3s/server/manifests";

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
      repo_branch=${lib.escapeShellArg repoBranch}
      deploy_key=${lib.escapeShellArg deployKeyPath}
      src=${lib.escapeShellArg sourceDir}
      manifest_dir=${lib.escapeShellArg manifestDir}
      known_hosts="/persist/srv/autopersist/known_hosts"

      has_source_checkout() {
        [ -d "$src/.git" ] \
          && [ -f "$src/deploy/sync-runtime.sh" ] \
          && git -C "$src" rev-parse --verify HEAD >/dev/null 2>&1
      }

      use_existing_checkout_or_fail() {
        if has_source_checkout; then
          echo "autopersist: remote update failed; using existing deploy-key-fetched checkout" >&2
          return 0
        fi
        echo "autopersist: clone failed and no existing checkout is available" >&2
        exit 1
      }

      if [ ! -s "$deploy_key" ]; then
        echo "autopersist: missing GitHub deploy key: $deploy_key" >&2
        exit 1
      fi

      install -d -m 0755 -o root -g root "$(dirname "$src")"
      touch "$known_hosts"
      chmod 0600 "$known_hosts"
      export GIT_SSH_COMMAND="ssh -i $deploy_key -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$known_hosts"
      export GIT_TERMINAL_PROMPT=0

      if [ -d "$src/.git" ]; then
        if git -C "$src" remote set-url origin "$repo_url" \
          && git -C "$src" fetch --depth=1 origin "$repo_branch" \
          && git -C "$src" checkout -B "$repo_branch" FETCH_HEAD \
          && git -C "$src" reset --hard FETCH_HEAD \
          && git -C "$src" clean -fdx; then
          :
        else
          use_existing_checkout_or_fail
        fi
      else
        tmp="$(mktemp -d "$(dirname "$src")/source.tmp.XXXXXX")"
        trap 'rm -rf "$tmp"' EXIT
        if git clone --depth=1 --branch "$repo_branch" "$repo_url" "$tmp/repo"; then
          rm -rf "$src"
          mv "$tmp/repo" "$src"
          rmdir "$tmp"
        else
          use_existing_checkout_or_fail
        fi
      fi

      has_source_checkout || use_existing_checkout_or_fail
      init_script="$src/deploy/sync-runtime.sh"
      if [ ! -x "$init_script" ]; then
        echo "autopersist: deployment script is not executable: $init_script" >&2
        exit 1
      fi

      export HOME=/root
      export MANIFEST_DIR="$manifest_dir"
      export AUTOPERSIST_STATE_DIR=${lib.escapeShellArg stateDir}
      export AUTOPERSIST_ENVIRONMENTS=${lib.escapeShellArg (lib.concatStringsSep " " (builtins.attrNames envSecretSpecs))}
      ${envExports}

      ${pkgs.bash}/bin/bash "$init_script"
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
    "d ${sourceDir} 0755 root root -"
    "d ${stateDir} 0755 root root -"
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
