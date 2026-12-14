#!/usr/bin/env bash
set -euo pipefail

dir="${MANIFEST_DIR:-/var/lib/rancher/k3s/server/manifests}"
mkdir -p "$dir"

for f in "$AUTHENTIK_DOMAINS_FILE" \
  "$AUTHENTIK_SECRET_KEY_FILE" \
  "$AUTHENTIK_POSTGRES_PASSWORD_FILE" \
  "$AUTHENTIK_BOOTSTRAP_HASH_FILE" \
  "$AUTHENTIK_OIDC_CLIENT_SECRET_FILE" \
  "$AUTHENTIK_API_TOKEN_FILE"; do
  if [ ! -r "$f" ]; then
    echo "authentik secrets not installed yet; keeping existing manifests"
    exit 0
  fi
done

domains=$(tr -s ' \n' '\n' < "$AUTHENTIK_DOMAINS_FILE" | grep -v '^$' || true)
if [ -z "$domains" ]; then
  echo "web_domains is empty; keeping existing manifests"
  exit 0
fi
for d in $domains; do
  if ! printf '%s' "$d" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
    echo "web_domains contains an invalid hostname; refusing to render" >&2
    exit 1
  fi
done

primary=$(printf '%s\n' "$domains" | head -n1)

yaml_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/''/g")"
}

secret_key=$(tr -d '\n' < "$AUTHENTIK_SECRET_KEY_FILE")
postgres_password=$(tr -d '\n' < "$AUTHENTIK_POSTGRES_PASSWORD_FILE")
bootstrap_hash=$(tr -d '\n' < "$AUTHENTIK_BOOTSTRAP_HASH_FILE")
oidc_client_secret=$(tr -d '\n' < "$AUTHENTIK_OIDC_CLIENT_SECRET_FILE")
api_token=$(tr -d '\n' < "$AUTHENTIK_API_TOKEN_FILE")

cat > "$dir/authentik-secret.yaml" <<YAML
apiVersion: v1
kind: Secret
metadata:
  name: authentik-env
  namespace: authentik
type: Opaque
stringData:
  AUTHENTIK_SECRET_KEY: $(yaml_quote "$secret_key")
  AUTHENTIK_POSTGRESQL__PASSWORD: $(yaml_quote "$postgres_password")
  AUTHENTIK_BOOTSTRAP_PASSWORD_HASH: $(yaml_quote "$bootstrap_hash")
  AUTHENTIK_ADMIN_APP_OIDC_CLIENT_SECRET: $(yaml_quote "$oidc_client_secret")
  AUTHENTIK_ADMIN_APP_API_TOKEN: $(yaml_quote "$api_token")
  AUTHENTIK_WEB__BASE_URL: $(yaml_quote "https://auth.$primary")
  AUTHENTIK_BOOTSTRAP_EMAIL: $(yaml_quote "admin@$primary")
YAML

bp=$(mktemp)
trap 'rm -f "$bp"' EXIT

{
  cat <<'BP'
version: 1
metadata:
  name: Autonomous pentesting service
  labels:
    blueprints.goauthentik.io/description: |
      Declares the admin-app OIDC provider, its client group, the sync service
      account, and a password + TOTP authentication flow.
entries:
  - model: authentik_flows.flow
    state: present
    identifiers:
      slug: autopersist-totp-setup
    attrs:
      name: Autopersist TOTP setup
      title: Set up two-factor authentication
      designation: stage_configuration
      authentication: require_authenticated
    id: totp-setup-flow
  - model: authentik_stages_authenticator_totp.authenticatortotpstage
    state: present
    identifiers:
      name: autopersist-totp
    attrs:
      configure_flow: !KeyOf totp-setup-flow
      digits: 6
      friendly_name: TOTP authenticator
    id: totp-stage
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 0
      stage: !KeyOf totp-stage
      target: !KeyOf totp-setup-flow
    attrs:
      re_evaluate_policies: true
  - model: authentik_flows.flow
    state: present
    identifiers:
      slug: autopersist-provider-invalidation
    attrs:
      name: Autopersist provider invalidation
      title: Signed out
      designation: invalidation
      authentication: none
    id: invalidation-flow
  - model: authentik_flows.flow
    state: present
    identifiers:
      slug: autopersist-authorization
    attrs:
      name: Autopersist authorization
      title: Authorize application
      designation: authorization
      authentication: require_authenticated
    id: authorization-flow
  - model: authentik_stages_identification.identificationstage
    state: present
    identifiers:
      name: autopersist-identification
    attrs:
      user_fields:
        - username
      show_matched_user: false
      pretend_user_exists: true
    id: identification-stage
  - model: authentik_stages_password.passwordstage
    state: present
    identifiers:
      name: autopersist-password
    attrs:
      backends:
        - authentik.core.auth.InbuiltBackend
      failed_attempts_before_cancel: 5
      failed_attempts_before_lockout: 10
    id: password-stage
  - model: authentik_stages_authenticator_validate.authenticatorvalidatestage
    state: present
    identifiers:
      name: autopersist-mfa
    attrs:
      device_classes:
        - totp
      not_configured_action: configure
      configuration_stages:
        - !KeyOf totp-stage
      last_auth_threshold: seconds=0
    id: mfa-stage
  - model: authentik_stages_authenticator_validate.authenticatorvalidatestage
    state: present
    identifiers:
      name: autopersist-mfa-validate
    attrs:
      device_classes:
        - totp
      not_configured_action: deny
      last_auth_threshold: seconds=0
    id: mfa-validate-stage
  - model: authentik_policies_expression.expressionpolicy
    state: present
    identifiers:
      name: autopersist-mfa-validation-required
    attrs:
      expression: |
        flow_plan = request.context.get("flow_plan")
        if not flow_plan:
            return True
        method_args = flow_plan.context.get("auth_method_args") or {}
        return "mfa_devices" not in method_args
    id: mfa-required-policy
  - model: authentik_stages_user_login.userloginstage
    state: present
    identifiers:
      name: autopersist-login-stage
    attrs:
      session_duration: hours=8
    id: user-login-stage
  - model: authentik_flows.flow
    state: present
    identifiers:
      slug: autopersist-login
    attrs:
      name: Autopersist login
      title: Sign in
      designation: authentication
      authentication: none
    id: login-flow
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 10
      stage: !KeyOf identification-stage
      target: !KeyOf login-flow
    attrs:
      re_evaluate_policies: true
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 20
      stage: !KeyOf password-stage
      target: !KeyOf login-flow
    attrs:
      re_evaluate_policies: true
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 30
      stage: !KeyOf mfa-stage
      target: !KeyOf login-flow
    attrs:
      re_evaluate_policies: true
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 35
      stage: !KeyOf mfa-validate-stage
      target: !KeyOf login-flow
    attrs:
      re_evaluate_policies: true
    id: mfa-validate-binding
  - model: authentik_policies.policybinding
    state: present
    identifiers:
      order: 0
      policy: !KeyOf mfa-required-policy
      target: !KeyOf mfa-validate-binding
    attrs:
      enabled: true
      negate: false
      timeout: 30
  - model: authentik_flows.flowstagebinding
    state: present
    identifiers:
      order: 100
      stage: !KeyOf user-login-stage
      target: !KeyOf login-flow
    attrs:
      re_evaluate_policies: true
  - model: authentik_stages_authenticator_validate.authenticatorvalidatestage
    state: present
    identifiers:
      name: default-authentication-mfa-validation
    attrs:
      device_classes:
        - totp
      not_configured_action: configure
      configuration_stages:
        - !KeyOf totp-stage
      last_auth_threshold: seconds=0
  - model: authentik_providers_oauth2.scopemapping
    state: present
    identifiers:
      name: autopersist-openid
    attrs:
      name: Autopersist OpenID
      scope_name: openid
      description: OpenID identity scope
      expression: |
        return {}
    id: scope-openid
  - model: authentik_providers_oauth2.scopemapping
    state: present
    identifiers:
      name: autopersist-profile
    attrs:
      name: Autopersist profile
      scope_name: profile
      description: Username and group memberships
      expression: |
        return {
            "name": request.user.name,
            "preferred_username": request.user.username,
            "groups": [group.name for group in request.user.all_groups()],
        }
    id: scope-profile
  - model: authentik_providers_oauth2.scopemapping
    state: present
    identifiers:
      name: autopersist-email
    attrs:
      name: Autopersist email
      scope_name: email
      description: Email address
      expression: |
        return {
            "email": request.user.email,
            "email_verified": False,
        }
    id: scope-email
  - model: authentik_core.group
    state: present
    identifiers:
      name: autopersist-clients
    attrs: {}
  - model: authentik_core.user
    state: present
    identifiers:
      username: admin-app-sync
    attrs:
      name: admin-app sync
      type: service_account
      path: service-accounts
      is_active: true
      permissions:
        - authentik_core.view_user
        - authentik_core.add_user
        - authentik_core.change_user
        - authentik_core.delete_user
        - authentik_core.reset_user_password
        - authentik_core.view_group
        - authentik_core.view_authenticatedsession
        - authentik_core.delete_authenticatedsession
    id: sync-user
  - model: authentik_core.token
    state: present
    identifiers:
      identifier: admin-app-sync-token
      intent: api
      expiring: false
      user: !KeyOf sync-user
    attrs:
      description: admin-app client provisioning
      key: !Env AUTHENTIK_ADMIN_APP_API_TOKEN
  - model: authentik_providers_oauth2.oauth2provider
    state: present
    identifiers:
      name: admin-app
    attrs:
      authorization_flow: !KeyOf authorization-flow
      authentication_flow: !KeyOf login-flow
      invalidation_flow: !KeyOf invalidation-flow
      client_type: confidential
      grant_types:
        - authorization_code
      client_id: admin-app
      client_secret: !Env AUTHENTIK_ADMIN_APP_OIDC_CLIENT_SECRET
      include_claims_in_id_token: true
      access_code_validity: minutes=1
      access_token_validity: minutes=5
      redirect_uris:
BP
  for d in $domains; do
    esc=$(printf '%s' "$d" | sed 's/\./\\./g')
    cat <<BP
        - matching_mode: strict
          url: https://admin.$d/oidc/callback
          redirect_uri_type: authorization
        - matching_mode: regex
          url: '^https://[0-9a-f]{32}\\.$esc/oidc/callback$'
          redirect_uri_type: authorization
        - matching_mode: strict
          url: https://admin.$d/
          redirect_uri_type: logout
        - matching_mode: regex
          url: '^https://[0-9a-f]{32}\\.$esc/$'
          redirect_uri_type: logout
BP
  done
  cat <<'BP'
      property_mappings:
        - !KeyOf scope-openid
        - !KeyOf scope-profile
        - !KeyOf scope-email
    id: oauth-provider
  - model: authentik_policies_expression.expressionpolicy
    state: present
    identifiers:
      name: autopersist-app-access
    attrs:
      expression: |
        return request.user.is_superuser or request.user.all_groups().filter(name="autopersist-clients").exists()
    id: app-access-policy
  - model: authentik_core.application
    state: present
    identifiers:
      slug: admin-app
    attrs:
      name: Autonomous pentesting service
      provider: !KeyOf oauth-provider
      meta_description: Operator and client areas
      policy_engine_mode: any
    id: admin-app-application
  - model: authentik_policies.policybinding
    state: present
    identifiers:
      order: 0
      target: !KeyOf admin-app-application
      policy: !KeyOf app-access-policy
    attrs:
      failure_result: true
BP
} > "$bp"

{
  cat <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: authentik-blueprints
  namespace: authentik
data:
  admin-app.yaml: |
YAML
  sed 's/^/    /' "$bp"
} > "$dir/authentik-blueprints.yaml"

{
  echo "apiVersion: networking.k8s.io/v1"
  echo "kind: Ingress"
  echo "metadata:"
  echo "  name: authentik"
  echo "  namespace: authentik"
  echo "  annotations:"
  echo "    traefik.ingress.kubernetes.io/router.priority: \"100\""
  echo "spec:"
  echo "  ingressClassName: traefik"
  echo "  rules:"
  # One canonical authorization host for every configured service domain, so
  # the browser has one OIDC issuer and one Authentik session cookie instead
  # of a separate identity session per apex.
  printf '    - host: "auth.%s"\n' "$primary"
  printf '      http: { paths: [ { path: /, pathType: Prefix, backend: { service: { name: authentik-server, port: { number: 80 } } } } ] }\n'
} > "$dir/authentik-ingress.yaml"

echo "rendered authentik secret, blueprint and ingress"
