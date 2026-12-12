# Automatic certificate management for the public ingress.
#
# The domain list and ACME contact are runtime secrets: concrete names stay in
# SOPS, never in Nix. The timer runs daily; lego renews only when the
# certificate is due, or immediately when the configured SAN set changes
# (`--force-cert-domains`).
#
# HTTP-01 is used because the apex nameservers have no API for DNS-01. While
# nginx is running, lego writes challenges into the webroot that the ingress
# vhost serves. If nginx is not running (first boot, or it failed because the
# certificate was missing), lego falls back to its standalone :80 listener and
# the script starts nginx after the certificate exists.
{ config
, lib
, pkgs
, relativeRepo
, ...
}:
let
  service = "s-delta-ingress-cert";
  unit = "${service}.service";
  acmeDir = "/var/lib/acme/ingress";
  challengeDir = "/var/lib/acme/acme-challenge";
  runtimeSopsFile = relativeRepo.sourcePath "secrets/s-delta-runtime.yaml";
  envPath = config.sops.secrets."ingress/env".path;

  renew = pkgs.writeShellApplication {
    name = service;
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.gnugrep
      pkgs.lego
      pkgs.systemd
    ];
    text = ''
      set -euo pipefail

      env_file=${lib.escapeShellArg envPath}
      acme_dir=${lib.escapeShellArg acmeDir}
      challenge_dir=${lib.escapeShellArg challengeDir}

      if [ ! -r "$env_file" ]; then
        echo "ingress certificate env is missing: $env_file" >&2
        exit 1
      fi

      set -a
      # shellcheck disable=SC1090
      . "$env_file"
      set +a

      require_env() {
        name="$1"
        if [ -z "$(printenv "$name" || true)" ]; then
          echo "required ingress certificate variable is missing: $name" >&2
          exit 1
        fi
      }

      words() {
        printf '%s\n' "$1" | tr ',\t\r\n' ' '
      }

      validate_name() {
        case "$1" in
          "" | *[!A-Za-z0-9.-]* | .* | *..* | *.)
            echo "invalid ingress certificate name: $1" >&2
            exit 1
            ;;
        esac
      }

      require_env INGRESS_ACME_EMAIL
      require_env INGRESS_TLS_DOMAINS

      primary=""
      domain_names=()
      domain_args=()

      add_domain() {
        local domain="$1"
        local existing

        [ -n "$domain" ] || return 0
        validate_name "$domain"

        for existing in "''${domain_names[@]}"; do
          if [ "$existing" = "$domain" ]; then
            return 0
          fi
        done

        if [ -z "$primary" ]; then
          primary="$domain"
        fi
        domain_names+=("$domain")
        domain_args+=(--domains "$domain")
      }

      for domain in $(words "$INGRESS_TLS_DOMAINS"); do
        add_domain "$domain"
      done

      [ -n "$primary" ] || {
        echo "INGRESS_TLS_DOMAINS resolved to an empty domain list" >&2
        exit 1
      }

      cert_name="''${INGRESS_CERT_NAME:-$primary}"
      validate_name "$cert_name"

      install -d -m 0755 -o root -g root "$acme_dir"
      install -d -m 0755 -o root -g root "$challenge_dir"

      nginx_active=0
      if systemctl is-active --quiet nginx.service; then
        nginx_active=1
      fi

      lego_args=(
        run
        --path "$acme_dir"
        --accept-tos
        --email "$INGRESS_ACME_EMAIL"
        --cert.name "$cert_name"
        --reuse-key
        --force-cert-domains
        "''${domain_args[@]}"
      )

      if [ "$nginx_active" -eq 1 ]; then
        # nginx serves /.well-known/acme-challenge/ from this webroot.
        lego_args+=(--http --http.webroot "$challenge_dir")
      else
        # No nginx: lego may bind :80 itself. nginx is started after install.
        lego_args+=(--http --http.address ":80")
      fi

      lego "''${lego_args[@]}"

      cert_crt="$acme_dir/certificates/$cert_name.crt"
      cert_key="$acme_dir/certificates/$cert_name.key"
      if [ ! -s "$cert_crt" ] || [ ! -s "$cert_key" ]; then
        echo "lego did not produce the expected ingress certificate files" >&2
        exit 1
      fi

      tmp_fullchain="$(mktemp "$acme_dir/fullchain.XXXXXX")"
      tmp_key="$(mktemp "$acme_dir/key.XXXXXX")"
      cleanup() {
        rm -f "$tmp_fullchain" "$tmp_key"
      }
      trap cleanup EXIT

      # lego's .crt is the leaf plus intermediate chain.
      cp "$cert_crt" "$tmp_fullchain"
      cp "$cert_key" "$tmp_key"
      chown nginx:nginx "$tmp_fullchain" "$tmp_key"
      chmod 0644 "$tmp_fullchain"
      chmod 0600 "$tmp_key"

      changed=0
      if [ ! -s "$acme_dir/fullchain.pem" ] || ! cmp -s "$tmp_fullchain" "$acme_dir/fullchain.pem"; then
        changed=1
      fi
      if [ ! -s "$acme_dir/key.pem" ] || ! cmp -s "$tmp_key" "$acme_dir/key.pem"; then
        changed=1
      fi

      mv -f "$tmp_fullchain" "$acme_dir/fullchain.pem"
      mv -f "$tmp_key" "$acme_dir/key.pem"
      trap - EXIT

      if [ "$changed" -eq 1 ] && systemctl is-active --quiet nginx.service; then
        systemctl try-reload-or-restart nginx.service
      fi

      if [ "$nginx_active" -ne 1 ]; then
        # A first boot without a certificate makes nginx fail before this unit
        # runs; clear its start-limit so the freshly installed cert can start it.
        systemctl reset-failed nginx.service 2>/dev/null || true
        systemctl start nginx.service
      fi
    '';
  };
in
{
  sops.secrets."ingress/env" = {
    sopsFile = runtimeSopsFile;
    mode = "0400";
    restartUnits = [ unit ];
  };

  systemd.tmpfiles.rules = [
    "d ${acmeDir} 0755 root root -"
    "d ${challengeDir} 0755 root root -"
  ];

  systemd.services.${service} = {
    description = "Obtain and renew the s-delta ingress certificate";
    after = [
      "network-online.target"
      "nginx.service"
    ];
    wants = [
      "network-online.target"
      "nginx.service"
    ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "10min";
    };
    preStart = ''
      until [ -r ${lib.escapeShellArg envPath} ]; do
        echo "ingress certificate: waiting for readable file: ${envPath}" >&2
        sleep 1
      done
    '';
    script = lib.getExe renew;
  };

  systemd.timers.${service} = {
    description = "Renew the s-delta ingress certificate";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      RandomizedDelaySec = "2h";
      Persistent = true;
    };
  };
}
