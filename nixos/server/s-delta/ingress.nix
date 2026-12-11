# The public ingress: nginx here, services on owned hardware.
#
# This host is the only machine with a public address. It terminates the
# connection and forwards to a mesh target, so the thing that scales with
# traffic is a stateless proxy (certs + a vhost) rather than a machine that also
# has to hold state.
#
# Two properties are deliberate:
#
#  * **Catch-all vhost.** `server_name _` means the ingress needs no domain
#    names to boot. Which host it serves is decided by the `Host` header, which
#    is forwarded to the upstream unchanged -- and concrete domains are a SOPS
#    value in this repo, not a `.nix` literal (see domain-onboarding.md).
#  * **Failure moves to the next upstream.** `max_fails`/`fail_timeout` plus
#    `proxy_next_upstream` is what makes "whichever node is on" true: the
#    ingress does not need to know which R730 is awake today.
{ config
, lib
, ...
}:
let
  cfg = config.local.ingress;
in
{
  options.local.ingress = {
    enable = lib.mkEnableOption "the public ingress (nginx -> nebula upstreams)";

    upstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "100.64.0.17"
        "100.64.0.16"
      ];
      example = [ "100.64.0.16:8080" ];
      description = ''
        Mesh `host:port` targets, tried in order. These are services on owned
        infrastructure, reached over `nebula.mesh` -- never a public address.

        A target that answers on its own port (not 80/443) keeps the ingress
        free of assumptions about how the service is deployed.
      '';
    };

    backupUpstreams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Targets used only while every primary is failing, in declaration order.
        Empty by default: the ingress targets the cluster nodes only. A laptop
        is not a fallback for a public site -- it is off, on a different network,
        and its state is not the cluster's state.
      '';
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
    # L4, not L7. TLS terminates in the cluster (cert-manager), so this box only
    # has to move bytes: SNI and the HTTP host header stay end-to-end, and the
    # certificate private keys never exist on the VPS at all.
    services.nginx = {
      enable = true;
      streamConfig = ''
        upstream k3s_tls {
        ${lib.concatMapStringsSep "\n" (s: "  server ${s}:443 max_fails=2 fail_timeout=10s;") cfg.upstreams}
        ${lib.concatMapStringsSep "\n" (s: "  server ${s}:443 backup;") cfg.backupUpstreams}
        }

        upstream k3s_http {
        ${lib.concatMapStringsSep "\n" (s: "  server ${s}:80 max_fails=2 fail_timeout=10s;") cfg.upstreams}
        ${lib.concatMapStringsSep "\n" (s: "  server ${s}:80 backup;") cfg.backupUpstreams}
        }

        server {
          listen 80;
          proxy_pass k3s_http;
          proxy_connect_timeout 3s;
          proxy_timeout 300s;
        }

        server {
          listen 443;
          proxy_pass k3s_tls;
          proxy_connect_timeout 3s;
          proxy_timeout 300s;
        }
      '';
    };
  };
}
