# Authentik, the cluster's identity provider.
#
# It owns every account and every second factor for the administrative and
# client surfaces. admin-app is an OIDC client of the `admin-app` provider and
# holds no passwords, TOTP seeds, or local login form of its own.
#
# Everything is declared here or rendered from SOPS into k3s's auto-deploy
# directory before k3s starts: no UI clicks, no `kubectl apply`. The custom
# blueprint configures the OIDC provider, the client group, the sync service
# account, and the authentication flow that requires password + TOTP, including
# forced TOTP enrolment on first sign-in.
{ config, lib, pkgs, relativeRepo, ... }:
let
  cfg = config.local.authentik;

  namespace = "authentik";

  # Pinned by index digest, not floating tag. `ghcr.io/goauthentik/server` is
  # the official server/worker image (2026.11.0); PostgreSQL 16-alpine matches
  # the upstream compose file.
  serverImage = "ghcr.io/goauthentik/server:2026.11.0@sha256:2621c13c611ef730d1c8bbc807bd4d7e2e786738347352f1c9cc05dcbd005398";
  postgresImage = "docker.io/library/postgres:16-alpine@sha256:38fc304aa5b136f221507ef048367b45c83eb46f171b72bb944de128966a79d6";

  domainsSecret = config.sops.secrets."web_domains".path;

  # All three stateful pieces share the control-plane node: the local-path
  # volumes are bound to the node that first mounts them, and server/worker
  # share the media volume.
  nodeSelector = { "kubernetes.io/hostname" = "s-k3s-tau"; };

  render = pkgs.writeShellApplication {
    name = "render-authentik-manifests";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
    ];
    excludeShellChecks = [ "SC2016" "SC2086" ];
    text =
      ''
        export AUTHENTIK_DOMAINS_FILE=${lib.escapeShellArg domainsSecret}
        export AUTHENTIK_SECRET_KEY_FILE=${lib.escapeShellArg config.sops.secrets."authentik_secret_key".path}
        export AUTHENTIK_POSTGRES_PASSWORD_FILE=${lib.escapeShellArg config.sops.secrets."authentik_postgres_password".path}
        export AUTHENTIK_BOOTSTRAP_HASH_FILE=${lib.escapeShellArg config.sops.secrets."authentik_bootstrap_password_hash".path}
        export AUTHENTIK_OIDC_CLIENT_SECRET_FILE=${lib.escapeShellArg config.sops.secrets."authentik_admin_app_oidc_client_secret".path}
        export AUTHENTIK_API_TOKEN_FILE=${lib.escapeShellArg config.sops.secrets."authentik_admin_app_api_token".path}
      ''
      + builtins.readFile ./render-authentik-manifests.sh;
  };

  blueprintVolume = {
    name = "blueprints";
    configMap.name = "authentik-blueprints";
  };
  dataVolume = {
    name = "data";
    persistentVolumeClaim.claimName = "authentik-data";
  };
  shmVolume = {
    name = "shm";
    emptyDir = { medium = "Memory"; sizeLimit = "512Mi"; };
  };
  dataVolumeMount = { name = "data"; mountPath = "/data"; };
  blueprintsMount = { name = "blueprints"; mountPath = "/blueprints/custom"; readOnly = true; };
  shmMount = { name = "shm"; mountPath = "/dev/shm"; };

  commonEnv = [
    { name = "AUTHENTIK_POSTGRESQL__HOST"; value = "authentik-postgresql"; }
    { name = "AUTHENTIK_POSTGRESQL__NAME"; value = "authentik"; }
    { name = "AUTHENTIK_POSTGRESQL__USER"; value = "authentik"; }
    { name = "AUTHENTIK_POSTGRESQL__SSLMODE"; value = "disable"; }
    { name = "AUTHENTIK_BLUEPRINTS_DIR"; value = "/blueprints"; }
    { name = "AUTHENTIK_DISABLE_UPDATE_CHECK"; value = "true"; }
    { name = "AUTHENTIK_DISABLE_STARTUP_ANALYTICS"; value = "true"; }
    { name = "AUTHENTIK_ERROR_REPORTING__ENABLED"; value = "false"; }
    { name = "AUTHENTIK_EMAIL__HOST"; value = "127.0.0.1"; }
    { name = "AUTHENTIK_EMAIL__PORT"; value = "25"; }
  ];

  dataPermissions = {
    name = "data-permissions";
    image = postgresImage;
    securityContext.runAsUser = 0;
    command = [ "/bin/sh" "-c" "chown -R 1000:1000 /data && chmod 0775 /data" ];
    volumeMounts = [ dataVolumeMount ];
  };

  # On a VM reboot k3s creates these pods before CoreDNS is serving; letting
  # the app exit on DNS failure would trigger Deployment backoff. Hold the
  # pod in init until PostgreSQL resolves and accepts the authentik database.
  waitForPostgres = {
    name = "wait-for-postgres";
    image = postgresImage;
    env = [
      {
        name = "PGPASSWORD";
        valueFrom.secretKeyRef = {
          name = "authentik-env";
          key = "AUTHENTIK_POSTGRESQL__PASSWORD";
        };
      }
    ];
    command = [
      "/bin/sh"
      "-c"
      "until psql -h authentik-postgresql -U authentik -d authentik -c 'select 1' >/dev/null 2>&1; do sleep 2; done"
    ];
  };

  # Shared between server and worker. The image is multi-env: server serves
  # HTTP and runs migrations, worker runs the task queue and the blueprint
  # watcher.
  authentikContainer = role: {
    name = role;
    image = serverImage;
    args = [ role ];
    envFrom = [
      { secretRef.name = "authentik-env"; }
    ];
    env = commonEnv;
    ports = lib.optionals (role == "server") [
      { name = "http"; containerPort = 9000; }
    ];
    volumeMounts = [ dataVolumeMount blueprintsMount shmMount ];
    resources = {
      requests = {
        cpu = "250m";
        memory = "512Mi";
      };
      limits = {
        cpu = "2";
        memory = "2Gi";
      };
    };
  };

  serverContainer = authentikContainer "server" // {
    startupProbe = {
      httpGet = { path = "/-/health/live/"; port = 9000; };
      failureThreshold = 60;
      periodSeconds = 10;
      timeoutSeconds = 5;
    };
    livenessProbe = {
      httpGet = { path = "/-/health/live/"; port = 9000; };
      periodSeconds = 10;
      timeoutSeconds = 5;
    };
    readinessProbe = {
      httpGet = { path = "/-/health/ready/"; port = 9000; };
      periodSeconds = 10;
      timeoutSeconds = 5;
    };
  };

  workerContainer = authentikContainer "worker";
in
{
  options.local.authentik = {
    enable = lib.mkEnableOption "Authentik identity provider for the cluster";
  };

  config = lib.mkIf cfg.enable {
    services.k3s.manifests.authentik.content = [
      {
        apiVersion = "v1";
        kind = "Namespace";
        metadata.name = namespace;
      }
      {
        apiVersion = "v1";
        kind = "PersistentVolumeClaim";
        metadata = {
          name = "authentik-data";
          namespace = namespace;
        };
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          storageClassName = "local-path";
          resources.requests.storage = "1Gi";
        };
      }
      {
        apiVersion = "v1";
        kind = "PersistentVolumeClaim";
        metadata = {
          name = "authentik-backup";
          namespace = namespace;
        };
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          storageClassName = "local-path";
          resources.requests.storage = "2Gi";
        };
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "authentik-postgresql";
          namespace = namespace;
          labels.app = "authentik-postgresql";
        };
        spec = {
          clusterIP = "None";
          selector.app = "authentik-postgresql";
          ports = [
            { name = "postgresql"; port = 5432; targetPort = 5432; }
          ];
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "StatefulSet";
        metadata = {
          name = "authentik-postgresql";
          namespace = namespace;
          labels.app = "authentik-postgresql";
        };
        spec = {
          serviceName = "authentik-postgresql";
          replicas = 1;
          selector.matchLabels.app = "authentik-postgresql";
          template = {
            metadata.labels.app = "authentik-postgresql";
            spec = {
              inherit nodeSelector;
              terminationGracePeriodSeconds = 30;
              initContainers = [
                {
                  name = "data-permissions";
                  image = postgresImage;
                  securityContext.runAsUser = 0;
                  command = [ "/bin/sh" "-c" "chown -R 70:70 /var/lib/postgresql/data && chmod 0700 /var/lib/postgresql/data" ];
                  volumeMounts = [{ name = "data"; mountPath = "/var/lib/postgresql/data"; }];
                }
              ];
              containers = [
                {
                  name = "postgresql";
                  image = postgresImage;
                  env = [
                    { name = "POSTGRES_DB"; value = "authentik"; }
                    { name = "POSTGRES_USER"; value = "authentik"; }
                    {
                      name = "POSTGRES_PASSWORD";
                      valueFrom.secretKeyRef = {
                        name = "authentik-env";
                        key = "AUTHENTIK_POSTGRESQL__PASSWORD";
                      };
                    }
                  ];
                  ports = [{ containerPort = 5432; }];
                  readinessProbe.exec.command = [ "pg_isready" "-d" "authentik" "-U" "authentik" ];
                  livenessProbe.exec.command = [ "pg_isready" "-d" "authentik" "-U" "authentik" ];
                  volumeMounts = [{ name = "data"; mountPath = "/var/lib/postgresql/data"; }];
                  resources = {
                    requests = {
                      cpu = "100m";
                      memory = "256Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "1Gi";
                    };
                  };
                }
              ];
            };
          };
          volumeClaimTemplates = [
            {
              metadata.name = "data";
              spec = {
                accessModes = [ "ReadWriteOnce" ];
                storageClassName = "local-path";
                resources.requests.storage = "2Gi";
              };
            }
          ];
        };
      }
      {
        apiVersion = "v1";
        kind = "Service";
        metadata = {
          name = "authentik-server";
          namespace = namespace;
          labels.app = "authentik-server";
        };
        spec = {
          selector.app = "authentik-server";
          ports = [
            { name = "http"; port = 80; targetPort = 9000; }
          ];
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "authentik-server";
          namespace = namespace;
          labels.app = "authentik-server";
        };
        spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels.app = "authentik-server";
          template = {
            metadata.labels.app = "authentik-server";
            spec = {
              inherit nodeSelector;
              terminationGracePeriodSeconds = 30;
              initContainers = [ dataPermissions waitForPostgres ];
              containers = [ serverContainer ];
              volumes = [ blueprintVolume dataVolume shmVolume ];
            };
          };
        };
      }
      {
        apiVersion = "apps/v1";
        kind = "Deployment";
        metadata = {
          name = "authentik-worker";
          namespace = namespace;
          labels.app = "authentik-worker";
        };
        spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels.app = "authentik-worker";
          template = {
            metadata.labels.app = "authentik-worker";
            spec = {
              inherit nodeSelector;
              terminationGracePeriodSeconds = 30;
              initContainers = [ dataPermissions waitForPostgres ];
              containers = [ workerContainer ];
              volumes = [ blueprintVolume dataVolume shmVolume ];
            };
          };
        };
      }
      {
        apiVersion = "batch/v1";
        kind = "CronJob";
        metadata = {
          name = "authentik-postgresql-dump";
          namespace = namespace;
        };
        spec = {
          schedule = "0 2 * * *";
          concurrencyPolicy = "Forbid";
          successfulJobsHistoryLimit = 3;
          failedJobsHistoryLimit = 3;
          jobTemplate.spec = {
            backoffLimit = 1;
            template.spec = {
              restartPolicy = "Never";
              inherit nodeSelector;
              containers = [
                {
                  name = "dump";
                  image = postgresImage;
                  securityContext.runAsUser = 0;
                  env = [
                    {
                      name = "PGPASSWORD";
                      valueFrom.secretKeyRef = {
                        name = "authentik-env";
                        key = "AUTHENTIK_POSTGRESQL__PASSWORD";
                      };
                    }
                  ];
                  command = [
                    "/bin/sh"
                    "-c"
                    ''
                        set -eu
                        dir = /backup
                        mkdir - p "$dir"
                        out="$dir/authentik-$(date -u +%Y%m%dT%H%M%SZ).sql.gz"
                      tmp="$out.tmp"
                      pg_dump -h authentik-postgresql -U authentik -d authentik \
                      --no-owner --no-privileges | gzip -c > "$tmp"
                      mv "$tmp" "$out"
                      find "$dir" -maxdepth 1 -name 'authentik-*.sql.gz' -type f -mtime +14 -delete
                    ''
                  ];
                  volumeMounts = [{ name = "backup"; mountPath = "/backup"; }];
                  resources = {
                    requests = {
                      cpu = "100m";
                      memory = "128Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "512Mi";
                    };
                  };
                }
              ];
              volumes = [
                { name = "backup"; persistentVolumeClaim.claimName = "authentik-backup"; }
              ];
            };
          };
        };
      }
    ];

    sops.secrets = {
      "web_domains".restartUnits = [
        "authentik-manifests.service"
        "admin-app-secrets.service"
        "admin-app-ingress.service"
      ];
      "authentik_secret_key" = {
        sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
        restartUnits = [ "authentik-manifests.service" ];
      };
      "authentik_postgres_password" = {
        sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
        restartUnits = [ "authentik-manifests.service" ];
      };
      "authentik_bootstrap_password_hash" = {
        sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
        restartUnits = [ "authentik-manifests.service" ];
      };
      "authentik_admin_app_oidc_client_secret" = {
        sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
        restartUnits = [ "authentik-manifests.service" "admin-app-secrets.service" ];
      };
      "authentik_admin_app_api_token" = {
        sopsFile = relativeRepo.sourcePath "secrets/k3s-cluster.yaml";
        restartUnits = [ "authentik-manifests.service" "admin-app-secrets.service" ];
      };
    };

    systemd.services.authentik-manifests = {
      description = "Render Authentik Secret, blueprint and Ingress from SOPS";
      wantedBy = [ "k3s.service" ];
      before = [ "k3s.service" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      serviceConfig.Type = "oneshot";
      serviceConfig.ExecStart = lib.getExe render;
    };
  };
}
