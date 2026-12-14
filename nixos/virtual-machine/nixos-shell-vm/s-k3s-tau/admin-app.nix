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
# application instead of Traefik's 404. That is the price of not being able to
# enumerate clients in advance.
#
# Hostnames are data (`web_domains` in SOPS), never literals here, so the
# Ingress is rendered at activation into k3s's auto-deploy directory -- the
# same mechanism the public site uses.
{ config
, inputs
, lib
, pkgs
, ...
}:
let
  cfg = config.local.adminApp;

  namespace = "admin";
  name = "admin-app";

  # What the workload serves. The application image comes from the
  # `autonomous-pentesting-service` flake as soon as it publishes
  # `packages.<system>.admin-image`; until then the placeholder is served, and
  # nothing here has to be edited to switch over.
  imageRef =
    if cfg.image != null then
      cfg.image
    else if cfg.imagePackage == null then
      "nginx:alpine"
    else
      "${cfg.imageName}:${cfg.imageTag}";

  secretPath = config.sops.secrets."web_domains".path;

  # Placeholder assets, used only while no application image exists. They keep
  # the wiring verifiable end to end: the Host routes, the Service answers, the
  # probe passes, and what is served says plainly that the application is not
  # built yet. The probe path does not change between the placeholder and the
  # real application, so switching images cannot silently fail readiness.
  placeholder = {
    apiVersion = "v1";
    kind = "ConfigMap";
    metadata = {
      inherit name namespace;
    };
    data = {
      "index.html" = ''
        <!doctype html>
        <meta charset="utf-8">
        <title>admin</title>
        <body style="font:20px system-ui;margin:40px">
        <h1>admin</h1>
        <p>The admin and client areas are wired to this service, but no
        application image exists yet, so a placeholder is served.</p>
        <p>The image is taken automatically from
        <code>autonomous-pentesting-service</code> as soon as that flake
        publishes <code>packages.&lt;system&gt;.admin-image</code>. Nothing is
        created here for a client until the application exists.</p>
        <p>Requirements baseline: autonomous-pentesting-service,
        <code>GAMP/URS</code>.</p>
        </body>
      '';
      "default.conf" = ''
        server {
          listen ${toString cfg.port};
          server_name _;

          location = /healthz {
            default_type text/plain;
            return 200 "ok\n";
          }

          location / {
            root /usr/share/nginx/html;
            index index.html;
          }
        }
      '';
    };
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
        echo "metadata: { name: ${name}, namespace: ${namespace} }"
        echo "spec:"
        echo "  ingressClassName: traefik"
        echo "  rules:"
        for d in $domains; do
          # Quoted: a leading `*` is not a valid plain YAML scalar.
          printf '    - host: "*.%s"\n' "$d"
          printf '      http: { paths: [ { path: /, pathType: Prefix, backend: { service: { name: ${name}, port: { number: ${toString cfg.port} } } } } ] }\n'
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
        Repository name the application image is built with. It must match what
        the `autonomous-pentesting-service` flake names its `admin-image`
        derivation, because a derivation's output path does not reveal its
        image reference.
      '';
    };

    imageTag = lib.mkOption {
      type = lib.types.str;
      default = "latest";
      description = "Tag the application image is built with.";
    };

    imagePackage = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = lib.attrByPath
        [ "packages" pkgs.stdenv.hostPlatform.system "admin-image" ]
        null
        inputs.autonomous-pentesting-service;
      defaultText = lib.literalExpression ''
        inputs.autonomous-pentesting-service.packages.''${system}.admin-image
      '';
      description = ''
        Nix-built containerd image, imported into the cluster on activation so
        the pod resolves a tag no registry has.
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
      type = lib.types.str;
      default = "s-k3s-tau";
      description = ''
        Node pinned to the workload. The image is imported into the control
        plane node's containerd only, so scheduling elsewhere would leave the
        pod pulling a tag no registry has.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.placeholder && cfg.imagePackage != null);
        message = "local.adminApp: a real imagePackage cannot be served with placeholder = true";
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
            selector.matchLabels.app = name;
            template = {
              metadata.labels.app = name;
              spec = {
                nodeSelector."kubernetes.io/hostname" = cfg.nodeName;
                containers = [
                  {
                    inherit name;
                    image = imageRef;
                    ports = [{ containerPort = cfg.port; }];
                    readinessProbe.httpGet = {
                      path = "/healthz";
                      port = cfg.port;
                    };
                    livenessProbe.httpGet = {
                      path = "/healthz";
                      port = cfg.port;
                    };
                    volumeMounts = lib.optionals cfg.placeholder [
                      {
                        name = "placeholder";
                        mountPath = "/usr/share/nginx/html/index.html";
                        subPath = "index.html";
                        readOnly = true;
                      }
                      {
                        name = "placeholder";
                        mountPath = "/etc/nginx/conf.d/default.conf";
                        subPath = "default.conf";
                        readOnly = true;
                      }
                    ];
                  }
                ];
                volumes = lib.optionals cfg.placeholder [
                  { name = "placeholder"; configMap.name = name; }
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
                port = 80;
                targetPort = cfg.port;
              }
            ];
          };
        }
      ];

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
  };
}
