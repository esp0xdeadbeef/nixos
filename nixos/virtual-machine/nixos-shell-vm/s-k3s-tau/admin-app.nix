# The operator admin area, and the per-client areas beside it.
#
# One application serves both surfaces, so both hostnames point at one Service.
# What separates the surfaces is the Host the edge forwards:
#
#   admin.<domain>              the operator's area
#   <client-id>.<domain>        one client's own area
#
# The client identifiers do not exist when this is deployed, so a concrete
# Ingress host cannot route them. Traefik's Ingress provider accepts a
# one-label wildcard host and turns it into a HostRegexp, which is the only
# declarative way to route identifiers that are created later. The wildcard
# covers `admin` too; the application decides which surface a Host belongs to,
# and a Host that is neither answers 404 rather than falling through to some
# other workload.
#
# Consequence worth knowing before adding a hostname: every single-label name
# under a configured domain that resolves to the edge now reaches this
# application instead of Traefik's 404. What a caller observes is unchanged
# (404); what changes is which component answers. The wildcard is the price of
# not being able to enumerate clients in advance.
#
# The Authentik hostname (`auth.<domain>`) is the one exception, and it has its
# own exact-Host Ingress in `authentik.nix` with a higher Traefik router
# priority. Without that explicit priority the regex rule generated from the
# wildcard is longer than the exact rule and Traefik would keep sending
# `auth.<domain>` here, where it would answer 404.
#
# Hostnames are data (`web_domains` in SOPS), never literals here, so the
# Ingress is rendered at activation into k3s's auto-deploy directory -- the
# same mechanism the public site uses.
#
# The image is supplied by an option and not by a flake input on purpose. The
# application repository is private, and `profiles/nixos/nix/flake-inputs.nix`
# puts *every* input into `nix.registry` and `nix.nixPath` on *every* host, so
# declaring a private input made each host's evaluation fetch it anonymously
# and fail (`HTTP error 404`) on the first `nixos-rebuild`. Adding the input is
# not the way to deliver this: publish the image to a registry and pin it by
# digest, or set `image`/`imagePackage` on the host that builds it.
{ config
, lib
, pkgs
, ...
}:
let
  cfg = config.local.adminApp;

  namespace = "admin";
  name = "admin-app";

  # The Service's port. The Ingress backend must name *this* port: pointing it
  # at the container port (cfg.port) makes Traefik drop the router with
  # "service port not found", which is a 404 that looks like an unused hostname.
  servicePort = 80;

  # What the workload serves. With no image supplied this is the placeholder,
  # which keeps the routing, Service and probes verifiable end to end without
  # pretending an application exists.
  imageRef =
    if cfg.image != null then
      cfg.image
    else if cfg.imagePackage == null then
      "nginx:alpine"
    else
      "${cfg.imageName}:${cfg.imageTag}";

  secretPath = config.sops.secrets."web_domains".path;

  # Placeholder configuration, used only while no application image exists. It
  # keeps the routing, Service and probe verifiable end to end while saying
  # nothing: every path answers 404, so an unbuilt service is indistinguishable
  # from an unused hostname, there is no page to index and no name to harvest.
  #
  # 404 and not 5xx on purpose: the edge retries `error timeout http_502
  # http_503 http_504` against the backup upstream, so a 5xx here would double
  # every request and hide the reason.
  #
  # The probe path stays 200 because the kubelet dials the pod directly. It is
  # also the one path reachable through the Ingress, which is why it answers a
  # bare `ok` and nothing about what this is.
  placeholder = {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = {
      inherit name namespace;
    };
    data."default.conf" = ''
      server {
        listen ${toString cfg.port};
        server_name _;

        location = /healthz {
          default_type text/plain;
          return 200 "ok\n";
        }

        location / {
          default_type text/plain;
          return 404 "not found\n";
        }
      }
    '';
  };

  renderIngress = pkgs.writeShellApplication {
    name = "render-admin-ingress";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
    ];
    excludeShellChecks = [ "SC2016" ];
    text = ''
      set -euo pipefail

      domains=$(tr -s ' \n' '\n' < ${lib.escapeShellArg secretPath} | grep -v '^$' || true)
      dir=/var/lib/rancher/k3s/server/manifests
      mkdir -p "$dir"

      {
        echo "apiVersion: networking.k8s.io/v1"
        echo "kind: Ingress"
        echo "metadata:"
        echo "  name: ${name}"
        echo "  namespace: ${namespace}"
        echo "  annotations:"
        echo "    traefik.ingress.kubernetes.io/router.priority: \"10\""
        echo "spec:"
        echo "  ingressClassName: traefik"
        echo "  rules:"
        for d in $domains; do
          # Quoted: a leading `*` is not a valid plain YAML scalar.
          printf '    - host: "*.%s"\n' "$d"
          printf '      http: { paths: [ { path: /, pathType: Prefix, backend: { service: { name: ${name}, port: { number: ${toString servicePort} } } } } ] }\n'
        done
      } > "$dir/admin-app-ingress.yaml"
    '';
  };
in
{
  options.local.adminApp = {
    enable = lib.mkEnableOption "the operator admin area and per-client areas";

    image = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Container image reference served at `admin.<domain>` and at
        `<client-id>.<domain>`. Left null, it follows `imagePackage`: the
        placeholder while no application image is published, otherwise
        `imageName:imageTag`.
      '';
    };

    imageName = lib.mkOption {
      type = lib.types.str;
      default = "admin-app";
      description = ''
        Repository name the application image is built with. A derivation's
        output path does not reveal its image reference, so this has to be
        stated next to `imagePackage`.
      '';
    };

    imageTag = lib.mkOption {
      type = lib.types.str;
      default = "latest";
      description = "Tag the application image is built with.";
    };

    imagePackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = ''
        Nix-built containerd image to import on activation, for an image that is
        not in a registry. Leave it null when the image is pulled by reference
        instead; importing and pulling the same workload is not a supported
        combination.
      '';
    };

    placeholder = lib.mkOption {
      type = lib.types.bool;
      default = cfg.imagePackage == null;
      defaultText = lib.literalExpression "local.adminApp.imagePackage == null";
      description = ''
        Serve the placeholder page and nginx configuration instead of trusting
        the image to answer `/` and `/healthz` itself.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Port the application listens on inside the pod.";
    };

    replicas = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        Replica count. One until the application's session and rate-limit state
        is shared; the URS requires server-side sessions and throttling, neither
        of which is safe across replicas without shared storage.
      '';
    };

    nodeName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Node the workload is pinned to, as a `kubernetes.io/hostname` selector.

        Only an *imported* image needs this: `services.k3s.images` puts it in
        one node's containerd, so anywhere else the pod would pull a tag no
        registry has. A pulled image needs no pin, and without one the pod runs
        on whichever cluster node is available -- there is no second pin to
        maintain and no reason to prefer the control plane.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.placeholder && cfg.imagePackage != null);
        message = "local.adminApp: a real imagePackage cannot be served with placeholder = true";
      }
      {
        # An imported image exists in exactly one node's containerd, so an
        # unpinned pod can land where the image is not and fail to pull a tag
        # that no registry carries.
        assertion = cfg.imagePackage == null || cfg.nodeName != null;
        message = "local.adminApp: importing imagePackage needs nodeName (the node that imports it)";
      }
    ];

    # `web_domains` is this service's hostname list; `web.nix` declares the
    # secret, this module only consumes its rendered path, like `pages.nix`.
    services.k3s.manifests.admin-app.content =
      [
        {
          apiVersion = "v1";
          kind = "Namespace";
          metadata.name = namespace;
        }
      ]
      ++ lib.optional cfg.placeholder placeholder
      ++ [
        {
          apiVersion = "apps/v1";
          kind = "Deployment";
          metadata = {
            inherit name namespace;
            labels.app = name;
          };
          spec = {
            inherit (cfg) replicas;
            strategy.type = "Recreate";
            selector.matchLabels.app = name;
            template = {
              metadata = {
                labels.app = name;
                annotations = lib.optionalAttrs (cfg.imagePackage != null) {
                  # A locally imported image keeps the same tag across rebuilds;
                  # stamping the package path into the pod template makes the
                  # Deployment recreate the pod when the image changes.
                  "autopersist/image-package" = toString cfg.imagePackage;
                };
              };
              spec = {
                # Only when an image is imported: a pulled image schedules
                # anywhere, and this cluster has two nodes for a reason.
                nodeSelector = lib.optionalAttrs (cfg.nodeName != null) {
                  "kubernetes.io/hostname" = cfg.nodeName;
                };
                containers = [
                  {
                    inherit name;
                    image = imageRef;
                    # The Nix-built image is imported into containerd, not
                    # pulled from a registry; `:latest` would otherwise make
                    # kubelet try to pull it every time.
                    imagePullPolicy = "IfNotPresent";
                    ports = [{ containerPort = cfg.port; }];
                    readinessProbe.httpGet = {
                      path = "/healthz";
                      port = cfg.port;
                    };
                    livenessProbe.httpGet = {
                      path = "/healthz";
                      port = cfg.port;
                    };
                    # Authentication is delegated to Authentik in the same
                    # cluster. The application gets its OIDC client credentials
                    # and API token from the Secret rendered from SOPS, plus
                    # the deployment's domain list; it stores no password, TOTP
                    # seed, or local login credential.
                    env = [
                      { name = "PORT"; value = toString cfg.port; }
                      { name = "DATA_DIR"; value = "/data"; }
                    ] ++ lib.optionals (!cfg.placeholder) [
                      {
                        name = "WEB_DOMAINS";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "WEB_DOMAINS"; };
                      }
                      {
                        name = "OIDC_ISSUER";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "OIDC_ISSUER"; };
                      }
                      {
                        name = "OIDC_CLIENT_ID";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "OIDC_CLIENT_ID"; };
                      }
                      {
                        name = "OIDC_CLIENT_SECRET";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "OIDC_CLIENT_SECRET"; };
                      }
                      {
                        name = "AUTHENTIK_API_URL";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "AUTHENTIK_API_URL"; };
                      }
                      {
                        name = "AUTHENTIK_API_TOKEN";
                        valueFrom.secretKeyRef = { name = "admin-app-env"; key = "AUTHENTIK_API_TOKEN"; };
                      }
                      { name = "AUTHENTIK_CLIENTS_GROUP"; value = "autopersist-clients"; }
                      { name = "OIDC_ADMIN_GROUP"; value = "authentik Admins"; }
                    ];
                    # Only the configuration is mounted for the placeholder: it
                    # serves no files, so there is nothing to keep in sync. The
                    # application keeps its state on the volume.
                    volumeMounts = lib.optionals cfg.placeholder [
                      {
                        name = "placeholder";
                        mountPath = "/etc/nginx/conf.d/default.conf";
                        subPath = "default.conf";
                        readOnly = true;
                      }
                    ] ++ lib.optionals (!cfg.placeholder) [
                      { name = "data"; mountPath = "/data"; }
                    ];
                  }
                ];
                volumes = lib.optionals cfg.placeholder [
                  { name = "placeholder"; configMap.name = name; }
                ] ++ lib.optionals (!cfg.placeholder) [
                  { name = "data"; persistentVolumeClaim.claimName = "admin-app-data"; }
                ];
              };
            };
          };
        }
        {
          apiVersion = "v1";
          kind = "Service";
          metadata = {
            inherit name namespace;
          };
          spec = {
            selector.app = name;
            ports = [
              {
                port = servicePort;
                targetPort = cfg.port;
              }
            ];
          };
        }
      ] ++ lib.optional (!cfg.placeholder) {
        # Clients, sessions and the audit trail live in SQLite under /data; the
        # cluster's default local-path class already exists, so this is the one
        # persistent object the application owns.
        apiVersion = "v1";
        kind = "PersistentVolumeClaim";
        metadata = {
          name = "admin-app-data";
          namespace = namespace;
        };
        spec = {
          accessModes = [ "ReadWriteOnce" ];
          storageClassName = "local-path";
          resources.requests.storage = "1Gi";
        };
      };

    # A Nix-built image is not in a registry, so activation imports it into the
    # node's containerd. k3s reads its auto-deploy directory and this image
    # directory before anything can schedule.
    services.k3s.images = lib.optional (cfg.imagePackage != null) cfg.imagePackage;
    systemd.services.admin-app-ingress = {
      description = "Render the admin and per-client Ingress from SOPS";
      wantedBy = [ "k3s.service" ];
      before = [ "k3s.service" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      serviceConfig.Type = "oneshot";
      serviceConfig.ExecStart = "${renderIngress}/bin/render-admin-ingress";
    };

    # The application's deployment data: the domain list and the OIDC/API
    # configuration pointing at Authentik. Rendered into a k8s Secret in the
    # auto-deploy directory, never as literals in a manifest.
    systemd.services.admin-app-secrets = {
      description = "Render the admin-app Secret from SOPS";
      wantedBy = [ "k3s.service" ];
      before = [ "k3s.service" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      path = [ pkgs.coreutils pkgs.gnugrep pkgs.gnused ];
      script =
        ''
          export WEB_DOMAINS_FILE=${lib.escapeShellArg secretPath}
          export OIDC_CLIENT_SECRET_FILE=${lib.escapeShellArg config.sops.secrets."authentik_admin_app_oidc_client_secret".path}
          export API_TOKEN_FILE=${lib.escapeShellArg config.sops.secrets."authentik_admin_app_api_token".path}
        ''
        + builtins.readFile ./render-admin-app-secret.sh;
      serviceConfig.Type = "oneshot";
      serviceConfig.RemainAfterExit = true;
    };
  };
}
