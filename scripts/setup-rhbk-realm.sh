#!/usr/bin/env bash
# Create the Keycloak realm and clients used by the agent identity guide.
#
# Creates the "openshell" realm with the openshell-cli client (public,
# browser login with S256 PKCE, Device Authorization Grant for machines
# without a browser) and the openshell-ci client (confidential,
# client_credentials for CI), the openshell-user and openshell-admin realm
# roles, and the openshell-test user holding both roles. Prints the CI
# client secret at the end.
#
# Safe to re-run: objects that already exist are skipped. Re-fetches the
# short-lived admin token if it expires mid-run.
#
# See guides/agent-identity-openshift.md.
set -euo pipefail

REALM=openshell

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for tool in oc jq curl; do command -v "$tool" >/dev/null || fail "Missing command: $tool"; done
oc cluster-info >/dev/null 2>&1 || fail 'Not connected to an OpenShift cluster.'

DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
[[ -n "$DOMAIN" ]] || fail 'Cluster ingress domain is empty.'
KC_URL="https://rhbk-rhbk.${DOMAIN}"

KC_PASS=$(oc get secret rhbk-initial-admin -n rhbk -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)
[[ -n "$KC_PASS" ]] || fail 'No rhbk-initial-admin secret in namespace rhbk; is the Keycloak instance running?'

new_token() {
    KC_TOKEN=$(curl -s "${KC_URL}/realms/master/protocol/openid-connect/token" \
        -d "client_id=admin-cli&grant_type=password&username=temp-admin&password=${KC_PASS}" \
        | jq -r .access_token)
    [[ -n "$KC_TOKEN" && "$KC_TOKEN" != null ]] || fail 'Could not get an admin token from the master realm.'
}

KCODE=''
kc_call() {
    # kc_call METHOD PATH [JSON] — prints the response body and sets KCODE.
    # Retries once with a fresh admin token on 401.
    local method=$1 path=$2 data=${3:-} out attempt
    for attempt in 1 2; do
        if [[ -n "$data" ]]; then
            out=$(curl -s -X "$method" "${KC_URL}/admin${path}" \
                -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
                -d "$data" -w '\n%{http_code}')
        else
            out=$(curl -s -X "$method" "${KC_URL}/admin${path}" \
                -H "Authorization: Bearer ${KC_TOKEN}" -w '\n%{http_code}')
        fi
        KCODE=${out##*$'\n'}
        if [[ "$KCODE" != 401 ]]; then
            printf '%s' "${out%$'\n'*}"
            return 0
        fi
        new_token
    done
    fail "Admin API answered 401 twice for ${method} ${path}."
}

create() {
    # create PATH WHAT JSON — POST JSON, tolerating 409 already-exists.
    local path=$1 what=$2 json=$3
    kc_call POST "$path" "$json" >/dev/null
    case "$KCODE" in 201|204|409) return 0 ;; esac
    fail "Creating ${what} failed: HTTP ${KCODE}."
}

CLI_CLIENT='{
  "clientId": "openshell-cli",
  "enabled": true,
  "publicClient": true,
  "standardFlowEnabled": true,
  "directAccessGrantsEnabled": false,
  "attributes": {"pkce.code.challenge.method": "S256", "oauth2.device.authorization.grant.enabled": "true"},
  "redirectUris": ["http://127.0.0.1:*"],
  "webOrigins": ["+"],
  "protocolMappers": [
    {
      "name": "audience-openshell-cli",
      "protocol": "openid-connect",
      "protocolMapper": "oidc-audience-mapper",
      "consentRequired": false,
      "config": {
        "included.client.audience": "openshell-cli",
        "id.token.claim": "false",
        "access.token.claim": "true"
      }
    }
  ]
}'

CI_CLIENT='{
  "clientId": "openshell-ci",
  "enabled": true,
  "publicClient": false,
  "serviceAccountsEnabled": true,
  "standardFlowEnabled": false,
  "protocolMappers": [
    {
      "name": "audience-openshell-cli",
      "protocol": "openid-connect",
      "protocolMapper": "oidc-audience-mapper",
      "consentRequired": false,
      "config": {
        "included.client.audience": "openshell-cli",
        "id.token.claim": "false",
        "access.token.claim": "true"
      }
    }
  ]
}'

TEST_USER='{"username":"openshell-test","enabled":true,"credentials":[{"type":"password","value":"openshell-test","temporary":false}]}'

new_token

create /realms "the ${REALM} realm" '{"realm":"openshell","enabled":true}'
create "/realms/${REALM}/clients" 'the openshell-cli client' "$CLI_CLIENT"
create "/realms/${REALM}/clients" 'the openshell-ci client' "$CI_CLIENT"
create "/realms/${REALM}/roles" 'the openshell-user role' '{"name":"openshell-user"}'
create "/realms/${REALM}/roles" 'the openshell-admin role' '{"name":"openshell-admin"}'
create "/realms/${REALM}/users" 'the openshell-test user' "$TEST_USER"

USER_ID=$(kc_call GET "/realms/${REALM}/users?username=openshell-test" | jq -r '.[0].id')
[[ -n "$USER_ID" && "$USER_ID" != null ]] || fail 'Could not look up the openshell-test user.'

ROLES=$(kc_call GET "/realms/${REALM}/roles" \
    | jq '[.[] | select(.name == "openshell-user" or .name == "openshell-admin")]')
create "/realms/${REALM}/users/${USER_ID}/role-mappings/realm" 'the role mappings' "$ROLES"

CI_ID=$(kc_call GET "/realms/${REALM}/clients?clientId=openshell-ci" | jq -r '.[0].id')
[[ -n "$CI_ID" && "$CI_ID" != null ]] || fail 'Could not look up the openshell-ci client.'

CI_SECRET=$(kc_call GET "/realms/${REALM}/clients/${CI_ID}/client-secret" | jq -r .value)
[[ -n "$CI_SECRET" && "$CI_SECRET" != null ]] || fail 'Could not read the openshell-ci client secret.'

curl -s --fail "${KC_URL}/realms/${REALM}/.well-known/openid-configuration" >/dev/null \
    || fail "Realm discovery does not answer at ${KC_URL}/realms/${REALM}."

echo "Realm ${REALM} is ready."
echo "Test user: openshell-test / openshell-test"
echo "CI client secret (OPENSHELL_OIDC_CLIENT_SECRET): ${CI_SECRET}"
