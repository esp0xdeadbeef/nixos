#!/usr/bin/env bash
set -euo pipefail

for f in "$WEB_DOMAINS_FILE" "$OIDC_CLIENT_SECRET_FILE" "$API_TOKEN_FILE"; do
  if [ ! -r "$f" ]; then
    echo "admin-app secrets not installed yet; keeping existing manifest"
    exit 0
  fi
done

domains=$(tr -s ' \n' '\n' < "$WEB_DOMAINS_FILE" | grep -v '^$' || true)
if [ -z "$domains" ]; then
  echo "web_domains is empty; keeping existing manifest"
  exit 0
fi
primary=$(printf '%s\n' "$domains" | head -n1)

yaml_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

domains_line=$(printf '%s\n' "$domains" | tr '\n' ' ')
client_secret=$(tr -d '\n' < "$OIDC_CLIENT_SECRET_FILE")
api_token=$(tr -d '\n' < "$API_TOKEN_FILE")

dir="${MANIFEST_DIR:-/var/lib/rancher/k3s/server/manifests}"
mkdir -p "$dir"
out="$dir/admin-app-secret.yaml"
{
  echo "apiVersion: v1"
  echo "kind: Secret"
  echo "metadata:"
  echo "  name: admin-app-env"
  echo "  namespace: admin"
  echo "type: Opaque"
  echo "stringData:"
  printf "  WEB_DOMAINS: %s\n" "$(yaml_quote "$domains_line")"
  printf "  OIDC_ISSUER: %s\n" "$(yaml_quote "https://auth.$primary/application/o/admin-app/")"
  printf "  OIDC_CLIENT_ID: %s\n" "$(yaml_quote "admin-app")"
  printf "  OIDC_CLIENT_SECRET: %s\n" "$(yaml_quote "$client_secret")"
  printf "  AUTHENTIK_API_URL: %s\n" "$(yaml_quote "http://authentik-server.authentik.svc.cluster.local:9000/api/v3")"
  printf "  AUTHENTIK_API_TOKEN: %s\n" "$(yaml_quote "$api_token")"
} > "$out"
cat "$out" | sed 's/\(: \).*/\1<redacted>/'
