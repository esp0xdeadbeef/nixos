# The public ingress: nginx TLS/ACME edge in front of the local k3s ingress node.
#
# This host is the only machine with a public address. It terminates TLS and
# forwards to the local k3s Traefik ingress (this host is itself a tainted,
# ingress-only k3s agent), so ingress routing and node failover are handled by
# Kubernetes rather than by guessing which control-plane node is awake.
#
# Two properties are deliberate:
#
#  * **Catch-all vhost.** `server_name _` means the ingress needs no domain
#    names to boot. Which host it serves is decided by the `Host` header, which
#    is forwarded to the upstream unchanged -- and concrete domains are a SOPS
#    value in this repo, not a `.nix` literal (see domain-onboarding.md).
#  * **Local ingress only.** The local Traefik DaemonSet instance on this host
#    is the only HTTP upstream. It routes to pods through Kubernetes, so a
#    remote node being off never causes nginx to dial a black-holed address.
# Portable public-edge ingress role.
#
# Owns public TLS/ACME termination and forwards to the local cluster ingress
# node over IPv4/loopback. Host-specific files are options so the same role
# can be deployed on s-delta or s-gamma: `runtimeDir` defaults to the host
# name and `runtimeSopsFile` selects that host's SOPS runtime document.
{ config
, lib
, pkgs
, profiles
, relativeRepo
, ...
}:
let
  cfg = config.local.ingress;
  securityService = "${config.networking.hostName}-security-txt-config";
  contextService = "${config.networking.hostName}-context-edge-config";
  httpPort = if cfg.shadow then 18080 else 80;
  httpsPort = if cfg.shadow then 18443 else 443;
  tlsFallbackPort = if cfg.shadow then 18444 else 4443;
  edgeRoutesScripts = import ./edge-routes-scripts.nix { inherit pkgs; };
  overlaySubnetsFile = pkgs.writeText "edge-overlay-subnets.json" (
    builtins.toJSON (lib.mapAttrs (_: cluster: cluster.subnet) profiles.nixos.network.nebula-clusters)
  );
in
{
  options.local.ingress = {
    enable = lib.mkEnableOption "the public ingress (nginx -> nebula upstreams)";

    shadow = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Render the portable edge role on shadow ports (18080/18443/18444) so the
        standby host (s-gamma) can be exercised in parallel with the live edge
        (s-delta) without taking over public ports 80/443 or mail ports. The
        active/passive switch is an operator deployment changing this flag and
        the legacy live listeners, never a k3s rejoin.
      '';
    };

    upstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # The local Traefik ingress node on this host listens on 8080 because
      # nginx owns the public 80/443 listener and terminates TLS/ACME here.
      default = [ "127.0.0.1:8080" ];
      example = [ "100.64.0.16:8080" ];
      description = ''
        `host:port` targets, tried in order. Primaries are local or mesh
        targets reached over `nebula.mesh` -- never a public address.

        A target that answers on its own port (not 80/443) keeps the ingress
        free of assumptions about how the service is deployed.
      '';
    };

    backupUpstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Targets used only while every primary is failing, in declaration order.
        The local k3s ingress node is the only HTTP upstream; remote Traefik
        nodes must not be fallbacks because a dead node would black-hole the
        request again.
      '';
    };

    runtimeDir = lib.mkOption {
      type = lib.types.str;
      default = "/run/${config.networking.hostName}";
      description = "Runtime directory holding rendered nginx route fragments.";
    };

    runtimeSopsFile = lib.mkOption {
      type = lib.types.path;
      default = relativeRepo.sourcePath "secrets/s-delta-runtime.yaml";
      description = "SOPS document carrying security_txt_domains and context_edge_routes for this edge host.";
    };

    tls = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Also listen on 443 with an existing certificate. Left off until the
          domain list is in SOPS: `security.acme` wants its names at build time,
          and this repo keeps concrete domains out of `.nix` files.
        '';
      };

      certificate = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/acme/ingress/fullchain.pem";
        description = "Full chain path, produced by whatever ACME client owns the domain list.";
      };

      certificateKey = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/acme/ingress/key.pem";
        description = "Private key path for `tls.certificate`.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.nginx = {
      enable = true;
      # Small responses are answered from here; the origin (the cluster) is only
      # hit on a miss. 10s freshness: the page changes rarely, and a stale-by-10s
      # cache is worth far more than a per-request round trip over the mesh.
      # Mail: raw IPv4 ports (25/587/143) are owned by the k3s LoadBalancer
      # Service (ServiceLB) on this ingress node, which load-balances over the
      # mail Deployment and follows pod rescheduling automatically. nginx is
      # left with only the two things ServiceLB does not do here: TLS
      # termination for 465/993 (clients validate the public ACME certificate)
      # and the IPv6 listeners (the single-stack k3s hostPort path is IPv4
      # only). Both dial the local ServiceLB hostPort via loopback, so the
      # backend choice is still the k3s Service, never a hardcoded node IP.
      streamConfig = ''
        include ${cfg.runtimeDir}/context-edge-stream.conf;

        # Public 443 is a TLS SNI pre-reader: one-label portal/app context
        # hosts and custom context host rules are passed raw to the
        # per-context edge filter (TLS terminates in the owning context); every
        # other name goes to the local nginx TLS vhost on 4443, which keeps
        # terminating the existing public certificate.
        server {
          listen ${toString httpsPort};
          listen [::]:${toString httpsPort};
          ssl_preread on;
          proxy_pass $context_edge_tls_backend;
          proxy_connect_timeout 3s;
          proxy_timeout 300s;
        }

        ${lib.optionalString (!cfg.shadow) ''
        # IPv6 public mail ports -> local k3s ServiceLB hostPort.
        server { listen [::]:25  ipv6only=on; proxy_pass 127.0.0.1:25;  proxy_connect_timeout 10s; }
        server { listen [::]:587 ipv6only=on; proxy_pass 127.0.0.1:587; proxy_connect_timeout 10s; }
        server { listen [::]:143 ipv6only=on; proxy_pass 127.0.0.1:143; proxy_connect_timeout 10s; }
        # Clients validate the name they dialled, so the public names must be
        # served by *this* certificate. 465/993 terminate TLS here and hand the
        # stream to the local ServiceLB submission/IMAP port.
        server {
          listen 465 ssl;
          listen [::]:465 ssl;
          ssl_certificate     ${cfg.tls.certificate};
          ssl_certificate_key ${cfg.tls.certificateKey};
          proxy_pass 127.0.0.1:587;
          proxy_connect_timeout 10s;
        }
        server {
          listen 993 ssl;
          listen [::]:993 ssl;
          ssl_certificate     ${cfg.tls.certificate};
          ssl_certificate_key ${cfg.tls.certificateKey};
          proxy_pass 127.0.0.1:143;
          proxy_connect_timeout 10s;
        }
        ''}
      '';

      appendHttpConfig = ''
        proxy_cache_path /var/cache/nginx/site levels=1:2 keys_zone=site:20m
                         max_size=1g inactive=10m use_temp_path=off;

        # The public site is static and keeps the catch-all CSP. Authentik's
        # login UI needs inline scripts/styles and data: images for the user
        # avatar and TOTP QR code; admin-app sends its own stricter CSP; and the
        # proxied application UIs (ARTEX Next.js inline bootstrap, PentAGI) own
        # their response policy. None of those hosts may inherit the catch-all.
        map $host $portal_upstream {
          hostnames;
          default ${lib.head cfg.upstreams};
          include ${cfg.runtimeDir}/portal-map.inc;
        }

        map $host $ingress_csp {
          default "default-src 'self'; frame-ancestors 'none'";
          "~^auth\." "";
          "~^admin\." "";
          "~^client\." "";
          "~^admin-[0-9a-f]{32}\." "";
          "~^client-[0-9a-f]{32}\." "";
          "~^artex-[0-9a-f]{32}\." "";
          "~^pentagi-[0-9a-f]{32}\." "";
          "~^openwebui-[0-9a-f]{32}\." "";
          "~^shell-[0-9a-f]{32}\." "";
          "~^git\." "";
        }

        include ${cfg.runtimeDir}/context-edge-http.conf;
        include ${cfg.runtimeDir}/security-txt-map.conf;
      '';
      recommendedProxySettings = true;
      recommendedTlsSettings = true;
      recommendedOptimisation = true;

      # Declared once so a vhost and a future per-host vhost cannot drift.
      upstreams.mesh.servers = lib.listToAttrs (
        lib.imap0
          (
            index: target:
              lib.nameValuePair target {
                # Every primary is equal; the backups are only consulted when the
                # primaries are marked down.
                backup = index >= lib.length cfg.upstreams;
              }
          )
          (cfg.upstreams ++ cfg.backupUpstreams)
      );

      virtualHosts."_ingress" = {
        default = true;
        serverName = "_";
        # When TLS is on, stream SNI pre-reading owns public 443 and forwards
        # non-context names here on 4443; 80 remains the plain HTTP listener.
        listen =
          if cfg.tls.enable then [
            { addr = "0.0.0.0"; port = tlsFallbackPort; ssl = true; }
            { addr = "[::]"; port = tlsFallbackPort; ssl = true; }
            { addr = "0.0.0.0"; port = httpPort; }
            { addr = "[::]"; port = httpPort; }
          ] else if cfg.shadow then [
            { addr = "0.0.0.0"; port = httpPort; }
            { addr = "[::]"; port = httpPort; }
          ] else [ ];

        # internet.nl scores a plain-HTTP 200 as "HTTPS redirect: failed"; the
        # vhost answers on both ports, so upgrade here. forceSSL/onlySSL cannot be
        # combined with addSSL (they are mutually exclusive), hence the explicit
        # check. ACME uses DNS-01, so nothing needs http-01 on this port.
        extraConfig = lib.mkIf cfg.tls.enable ''
          if ($scheme = http) {
            return 301 https://$host$request_uri;
          }
        '';

        addSSL = cfg.tls.enable;
        sslCertificate = lib.mkIf cfg.tls.enable cfg.tls.certificate;
        sslCertificateKey = lib.mkIf cfg.tls.enable cfg.tls.certificateKey;

        # Everything as raw config: the location submodule's typed options do not
        # cover `default_type` with a `return`, and the point of this route is to
        # read `$upstream_cache_status`, which is only available there.
        # A cached HEAD of the site: the response headers say what the edge
        # knows, and a down cluster turns the whole route into 502 rather than a
        # stale "OK". `x-cache: HIT|MISS|EXPIRED` is the answer to "was this
        # answered from here", `x-origin` to "what did the cluster say".
        locations."= /status" = {
          proxyPass = "http://$portal_upstream/";
          extraConfig = ''
            proxy_next_upstream error timeout http_502 http_503 http_504;
            proxy_next_upstream_tries 3;
            proxy_connect_timeout 3s;
            proxy_cache site;
            proxy_cache_valid 200 5s;
            # nginx replaces inherited add_header directives as soon as a
            # location declares one, so the security headers are repeated here.
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            add_header Content-Security-Policy $ingress_csp always;
            add_header X-Frame-Options "DENY" always;
            add_header X-Cache $upstream_cache_status always;
            add_header X-Origin $upstream_status always;
            add_header Cache-Control "no-store" always;
          '';
        };

        # internet.nl recommends security.txt. Raw config, because the typed
        # `return` option mangles a multi-line body; the contact is derived from
        # the requested host so no domain is written here. Subdomains redirect
        # to the apex security.txt only when the Host matches an apex listed in
        # SOPS (`security_txt_domains`); this is an allow-list, so an arbitrary
        # Host header can never turn this into an open redirect.
        locations."= /.well-known/security.txt" = {
          extraConfig = ''
            if ($security_txt_apex != "") {
              return 301 https://$security_txt_apex/.well-known/security.txt;
            }
            default_type text/plain;
            return 200 "Contact: mailto:postmaster@$host\nExpires: 2027-12-31T00:00:00.000Z\nPreferred-Languages: en\n";
            add_header Cache-Control "no-store" always;
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            add_header Content-Security-Policy $ingress_csp always;
            add_header X-Frame-Options "DENY" always;
          '';
        };

        locations."= /healthz" = {
          # Reflect the real backend health instead of answering 200 from nginx
          # regardless of whether the ingress route has a live pod. No cache:
          # a health check must never be served stale.
          proxyPass = "http://$portal_upstream/healthz";
          extraConfig = ''
            proxy_next_upstream error timeout http_502 http_503 http_504;
            proxy_next_upstream_tries 1;
            proxy_connect_timeout 3s;
            proxy_read_timeout 15s;
            # nginx replaces inherited add_header directives as soon as a
            # location declares one, so the security headers are repeated here.
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            add_header Content-Security-Policy $ingress_csp always;
            add_header X-Frame-Options "DENY" always;
            add_header Cache-Control "no-store" always;
          '';
        };

        locations."/" = {
          proxyPass = "http://$portal_upstream";
          proxyWebsockets = true;
          extraConfig = ''
            # Retry the next upstream on a connect failure or a 502/504, so a
            # rebooting R730 costs a retry instead of a broken page.
            proxy_next_upstream error timeout http_502 http_503 http_504;
            proxy_next_upstream_tries 3;
            proxy_connect_timeout 3s;
            # nginx replaces inherited add_header directives as soon as a
            # location declares one, so the security headers are repeated here.
            add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;
            add_header X-Content-Type-Options "nosniff" always;
            add_header Referrer-Policy "strict-origin-when-cross-origin" always;
            add_header Content-Security-Policy $ingress_csp always;
            add_header X-Frame-Options "DENY" always;
            add_header X-Cache $upstream_cache_status always;
            proxy_cache site;
            proxy_cache_valid 200 10s;
            # Without $host the cache returns one host's page for another:
            # measured a wildcard request answered with the admin page.
            proxy_cache_key "$scheme$host$request_uri";
          '';
        };
      };
    };

    sops.secrets.security_txt_domains = {
      sopsFile = cfg.runtimeSopsFile;
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "${securityService}.service" "nginx.service" ];
    };

    sops.secrets.context_edge_routes = {
      sopsFile = cfg.runtimeSopsFile;
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "${contextService}.service" "nginx.service" ];
    };

    systemd.tmpfiles.rules = [
      "d ${cfg.runtimeDir} 0755 root root -"
    ];

    systemd.services.${securityService} = {
      description = "Render the security.txt apex allow-list from SOPS";
      before = [ "nginx.service" ];
      requiredBy = [ "nginx.service" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      path = [
        pkgs.bash
        pkgs.coreutils
        pkgs.gnugrep
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        domains_file=${lib.escapeShellArg config.sops.secrets.security_txt_domains.path}
        out=${cfg.runtimeDir}/security-txt-map.conf
        if [ ! -r "$domains_file" ]; then
          echo "security.txt domains secret is not readable: $domains_file" >&2
          exit 1
        fi
        domains=$(tr -s ' \n,' '\n' < "$domains_file" | grep -v '^$' || true)
        [ -n "$domains" ] || {
          echo "security.txt domains secret is empty" >&2
          exit 1
        }
        tmp="$(mktemp ${cfg.runtimeDir}/security-txt-map.conf.XXXXXX)"
        trap 'rm -f "$tmp"' EXIT
        {
          echo 'map $host $security_txt_apex {'
          echo '  hostnames;'
          echo '  default "";'
          for d in $domains; do
            case "$d" in
              [a-z0-9]*.[a-z0-9]*)
                ;;
              *)
                echo "invalid domain in security.txt domains secret: $d" >&2
                exit 1
                ;;
            esac
            printf '  %s "";\n' "$d"
            printf '  *.%s %s;\n' "$d" "$d"
          done
          echo '}'
        } > "$tmp"
        chmod 0644 "$tmp"
        mv -f "$tmp" "$out"
        trap - EXIT
      '';
    };

    systemd.services.${contextService} = {
      description = "Render public-edge context routing from SOPS";
      before = [ "nginx.service" ];
      requiredBy = [ "nginx.service" ];
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
      path = [
        pkgs.python3
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        routes_file=${lib.escapeShellArg config.sops.secrets.context_edge_routes.path}
        if [ ! -r "$routes_file" ]; then
          echo "context edge routes secret is not readable: $routes_file" >&2
          exit 1
        fi
        install -d -m 0755 ${cfg.runtimeDir}
        python3 ${edgeRoutesScripts}/render-context-routes.py \
          --overlay-subnets ${overlaySubnetsFile} \
          --http-port ${toString httpPort} \
          --tls-fallback-port ${toString tlsFallbackPort} \
          "$routes_file" ${cfg.runtimeDir}
      '';
    };
  };
}
