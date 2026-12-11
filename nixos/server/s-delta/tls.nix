# Certificates for the public ingress.
#
# HTTP-01, not DNS-01: the apex's nameservers are the registrar's, so the only
# challenge the ingress can answer by itself is `/.well-known/acme-challenge/`.
# That constrains what can be issued here to *exact* names -- a wildcard
# needs a TXT record at the apex and therefore either an API at
# the registrar or a delegation of a subdomain to knot (lego's rfc2136
# provider). When that exists, add `dns.provider = "rfc2136"` here and the
# challenge stops needing port 80 at all.
#
# The domain list is a SOPS value, never a `.nix` literal (domain-onboarding.md),
# so this module wires a lego unit rather than build-time `extraDomainNames`:
# `security.acme` wants its names at evaluation time, and it must not have them.
{ config
, lib
, pkgs
, ...
}:
let
  acmeDir = "/var/lib/acme/ingress";
  webroot = "/var/lib/acme/webroot";
  certPath = "${acmeDir}/fullchain.pem";
  keyPath = "${acmeDir}/key.pem";
in
{
  sops.secrets = {
    "ingress_domains" = {
      sopsFile = ../../../secrets/s-delta-runtime.yaml;
      restartUnits = [ "ingress-cert.service" ];
    };
    "ingress_acme_email" = {
      sopsFile = ../../../secrets/s-delta-runtime.yaml;
      restartUnits = [ "ingress-cert.service" ];
    };
  };

  local.ingress.tls = {
    enable = true;
    certificate = certPath;
    certificateKey = keyPath;
  };

  # nginx cannot start without the files it is told to serve, so a self-signed
  # pair is created before it if the real certificate is not there yet. lego
  # replaces it on the first successful run; until then the ingress is at least
  # answering (with a browser warning) instead of failing to boot.
  systemd.services.ingress-bootstrap-cert = {
    description = "Create a placeholder TLS certificate for the ingress";
    before = [ "nginx.service" ];
    wantedBy = [ "nginx.service" ];
    path = [ pkgs.openssl pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      mkdir -p ${acmeDir}
      if [ ! -s ${certPath} ] || [ ! -s ${keyPath} ]; then
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
          -nodes -days 1 -subj "/CN=ingress.invalid" \
          -keyout ${keyPath} -out ${certPath}
      fi
      # Ownership is enforced on every start, not only when creating: the files
      # already exist after a renewal or a restore, and nginx still has to be
      # able to read them.
      chown ${config.services.nginx.user}:${config.services.nginx.group} ${certPath}
      chown ${config.services.nginx.user}:${config.services.nginx.group} ${keyPath}
      chmod 644 ${certPath}
      chmod 600 ${keyPath}
    '';
  };

  systemd.services.ingress-cert = {
    description = "Obtain or renew the ingress certificate (lego, HTTP-01)";
    wants = [ "network-online.target" "nginx.service" ];
    after = [ "network-online.target" "nginx.service" ];
    path = [ pkgs.lego pkgs.coreutils pkgs.systemd ];
    serviceConfig.Type = "oneshot";
    script = ''
      set -euo pipefail
      mkdir -p ${acmeDir} ${webroot}
      domains=$(tr -s ' \n' '\n' < ${config.sops.secrets."ingress_domains".path} | grep -v '^$')
      args=()
      for d in $domains; do args+=(--domains "$d"); done
      # lego 5.x moved every issuing flag onto the `run` subcommand.
      ${pkgs.lego}/bin/lego run --accept-tos \
        --email "$(cat ${config.sops.secrets."ingress_acme_email".path})" \
        --path ${acmeDir} --pem \
        --http --http.webroot ${webroot} \
        "''${args[@]}"
      # lego writes per-domain files; nginx wants one pair.
      first=$(ls -1 ${acmeDir}/certificates/*.crt | head -1)
      # nginx runs as its own user (User=nginx), so root-owned 0600 is unreadable
      # to it: hand both files to that user.
      install -m 644 -o ${config.services.nginx.user} -g ${config.services.nginx.group} "$first" ${certPath}
      install -m 600 -o ${config.services.nginx.user} -g ${config.services.nginx.group} "''${first%.crt}.key" ${keyPath}
      ${pkgs.systemd}/bin/systemctl try-reload-or-restart nginx.service
    '';
    startAt = "daily";
  };

  # The challenge path must be served on :80 for every host name.
  services.nginx.virtualHosts."_ingress".locations."/.well-known/acme-challenge/" = {
    root = webroot;
    extraConfig = "default_type text/plain;";
  };
}
