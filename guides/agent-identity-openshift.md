# Agent identity with OpenShell on OpenShift

> **Midstream Documentation**
>
> Experimental, do not use in production. This guide continues [Get started with OpenShell on OpenShift](getting-started-openshell-openshift.md). Finish that guide first.

The getting-started guide leaves the gateway on mTLS with client certificates. This guide replaces that with OIDC login and adds a SPIFFE layer so sandbox workloads can prove their identity to external services:

```text
Human or CI client
  └─ OIDC issuer → OIDC token → OpenShell gateway

Sandbox supervisor
  └─ gateway-issued session JWT → sandbox-scoped gateway RPCs

Sandbox workload
  └─ SPIRE Workload API → JWT-SVID → token exchange → short-lived provider token
```

Any OIDC issuer advertising S256 PKCE and `client_credentials` works; the examples use the Red Hat build of Keycloak (RHBK). The cluster's own OAuth server does not qualify: OpenShift OAuth has no `client_credentials` grant, and the Kubernetes OIDC discovery document has no token endpoint.

Commands use the versions pinned by the getting-started guide: chart `0.1.7`, images `v0.1.7-rhaiv.0`.

## Prerequisites

- The [getting-started guide](getting-started-openshell-openshift.md) completed through its status check.
- OpenShift 4.21 or later, with cluster-admin access.
- Permission to install operators from the Red Hat Operators catalog.
- The `jq` command-line tool, for the Keycloak Admin API calls.
- A test cluster and test credentials. Do not reuse production secrets.

Run all commands from your local machine, from a checkout of this repository.

## Install the RHBK operator

```shell
oc create ns rhbk
oc apply -f - <<'EOF'
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: rhbk
  namespace: rhbk
spec:
  targetNamespaces: ["rhbk"]
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: rhbk-operator
  namespace: rhbk
spec:
  name: rhbk-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  channel: stable-v26.6
  installPlanApproval: Automatic
EOF
```

Wait for the CSV:

```shell
oc get csv -n rhbk
```

Expect the `rhbk-operator` CSV in `Succeeded`. The channel is rolling, so the patch version can differ from this guide.

## Create the Keycloak instance

Keycloak needs an external database and hostname. Do not use `dev-file`; it does not survive pod restarts. Deploy the repository's PostgreSQL manifest in `rhbk`, the same one the getting-started guide uses for its optional external database:

```shell
sed 's/namespace: openshell/namespace: rhbk/g' common/postgresql.yaml | oc apply -f -
oc rollout status deployment/postgresql -n rhbk --timeout=180s
```

Then create the Keycloak instance pointing at it:

```shell
DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')

oc apply -f - <<EOF
apiVersion: k8s.keycloak.org/v2beta1
kind: Keycloak
metadata:
  name: rhbk
  namespace: rhbk
spec:
  instances: 1
  hostname:
    hostname: https://rhbk-rhbk.${DOMAIN}
  ingress:
    enabled: true
  http:
    httpEnabled: true
  db:
    vendor: postgres
    host: postgresql.rhbk.svc.cluster.local
    database: openshell
    usernameSecret:
      name: postgresql-credentials
      key: POSTGRESQL_USER
    passwordSecret:
      name: postgresql-credentials
      key: POSTGRESQL_PASSWORD
EOF

oc wait --for=condition=Ready keycloak/rhbk -n rhbk --timeout=600s
```

The hostname is a full `https://` URL on purpose. The instance serves plain HTTP behind the edge-terminated Route, and without the scheme in the hostname, discovery advertises an `http://` issuer, which the OpenShell CLI rejects as a mismatch.

Get the initial admin credentials from the Secret the operator created:

```shell
oc get secrets -n rhbk | grep admin
```

The edge-terminated Route uses the cluster's default ingress certificate, publicly signed on ROSA, so no extra CA is needed. With a custom ingress CA, put the chain in a ConfigMap under `ca.crt` and add `server.oidc.caConfigMapName` below.

## Create the realm and clients

Get an admin token from the `master` realm:

```shell
DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
KC_URL="https://rhbk-rhbk.${DOMAIN}"
KC_PASS=$(oc get secret rhbk-initial-admin -n rhbk -o jsonpath='{.data.password}' | base64 -d)

KC_TOKEN=$(curl -s "${KC_URL}/realms/master/protocol/openid-connect/token" \
  -d "client_id=admin-cli&grant_type=password&username=temp-admin&password=${KC_PASS}" \
  | jq -r .access_token)
```

The admin token is short-lived, around a minute. If a call returns `401 Unauthorized`, re-run this block to mint a fresh token; everything before the failure has already been applied. A stale token cascades confusingly: failed lookups make `jq` print `Cannot index object with number`, an empty `USER_ID` turns the role-mapping URL into `users//role-mappings` and the server answers `missingNormalization`.

Create the `openshell` realm:

```shell
curl -s -X POST "${KC_URL}/admin/realms" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{"realm":"openshell","enabled":true}'
```

Create the public client for humans. Authorization Code flow with S256 PKCE, loopback redirect for the CLI callback:

```shell
curl -s -X POST "${KC_URL}/admin/realms/openshell/clients" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{
    "clientId": "openshell-cli",
    "enabled": true,
    "publicClient": true,
    "standardFlowEnabled": true,
    "directAccessGrantsEnabled": false,
    "attributes": {"pkce.code.challenge.method": "S256"},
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
```

Without the audience mapper, Keycloak issues browser-flow tokens with `aud=account`, and the gateway rejects them: `invalid token: InvalidAudience`.

Create the confidential CI client with a service account. The audience mapper makes its tokens carry `aud=openshell-cli`, so one gateway audience covers both clients:

```shell
curl -s -X POST "${KC_URL}/admin/realms/openshell/clients" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{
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
```

Create two realm roles and a test user for the browser login. The gateway's Helm configuration reads these role names from the token's `realm_access.roles` claim: `openshell-admin` makes a user a platform admin, `openshell-user` a standard user:

```shell
curl -s -X POST "${KC_URL}/admin/realms/openshell/roles" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{"name":"openshell-user"}'

curl -s -X POST "${KC_URL}/admin/realms/openshell/roles" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{"name":"openshell-admin"}'

curl -s -X POST "${KC_URL}/admin/realms/openshell/users" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d '{"username":"openshell-test","enabled":true,"credentials":[{"type":"password","value":"openshell-test","temporary":false}]}'

USER_ID=$(curl -s "${KC_URL}/admin/realms/openshell/users?username=openshell-test" \
  -H "Authorization: Bearer ${KC_TOKEN}" | jq -r '.[0].id')
ROLES=$(curl -s "${KC_URL}/admin/realms/openshell/roles" \
  -H "Authorization: Bearer ${KC_TOKEN}" \
  | jq '[.[] | select(.name == "openshell-user" or .name == "openshell-admin")]')
curl -s -X POST "${KC_URL}/admin/realms/openshell/users/${USER_ID}/role-mappings/realm" \
  -H "Authorization: Bearer ${KC_TOKEN}" -H "Content-Type: application/json" \
  -d "${ROLES}"
```

For more than a couple of users, assign the roles to a realm group in RHBK instead of to each user.

Retrieve the CI client secret when you need `OPENSHELL_OIDC_CLIENT_SECRET`:

```shell
CI_ID=$(curl -s "${KC_URL}/admin/realms/openshell/clients?clientId=openshell-ci" \
  -H "Authorization: Bearer ${KC_TOKEN}" | jq -r '.[0].id')
curl -s "${KC_URL}/admin/realms/openshell/clients/${CI_ID}/client-secret" \
  -H "Authorization: Bearer ${KC_TOKEN}" | jq -r .value
```

Check discovery before pointing the gateway at it:

```shell
curl --fail --silent "https://rhbk-rhbk.${DOMAIN}/realms/openshell/.well-known/openid-configuration"
```

## Point the gateway at the issuer

```shell
RHBK_ISSUER="https://rhbk-rhbk.${DOMAIN}/realms/openshell"

helm upgrade openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --version 0.1.7 \
  --namespace openshell \
  --reuse-values \
  --set server.auth.allowUnauthenticatedUsers=false \
  --set server.tls.enableMtls=false \
  --set server.tls.clientCaSecretName="" \
  --set server.oidc.issuer="${RHBK_ISSUER}" \
  --set server.oidc.audience=openshell-cli \
  --set server.oidc.rolesClaim=realm_access.roles \
  --set server.oidc.adminRole=openshell-admin \
  --set server.oidc.userRole=openshell-user
```

Both `server.tls.enableMtls=false` and an empty `clientCaSecretName` are required for HTTPS without client certificates. Keep the passthrough Route and server certificate from the getting-started guide. `adminRole` and `userRole` map the realm roles to gateway access; without them, no authenticated user can administer workspaces, and the first login dead-ends at workspace membership.

## Log in from the CLI

Register the gateway under a new name. The getting-started guide already registered `openshift` for mTLS, and `gateway add` does not overwrite existing names:

```shell
ROUTE_HOST="openshell-openshell.${DOMAIN}"

openshell gateway add "https://${ROUTE_HOST}" \
  --name openshift-demo \
  --oidc-issuer "${RHBK_ISSUER}" \
  --oidc-client-id openshell-cli \
  --oidc-audience openshell-cli
```

The gateway's server certificate is signed by the chart's private CA. Put the CA where the new registration expects it, or every connection fails with `invalid peer certificate: UnknownIssuer`:

```shell
umask 077
mkdir -p "${XDG_CONFIG_HOME:-$HOME/.config}/openshell/gateways/openshift-demo/mtls"
oc -n openshell get secret openshell-client-tls \
  -o jsonpath='{.data.ca\.crt}' | base64 -d \
  > "${XDG_CONFIG_HOME:-$HOME/.config}/openshell/gateways/openshift-demo/mtls/ca.crt"
```

Then log in and verify:

```shell
openshell gateway login openshift-demo
openshell gateway select openshift-demo
openshell status
```

`gateway add` opens a browser and completes the OIDC login as part of registration. Sign in as the test user created earlier: `openshell-test` / `openshell-test`. `gateway login` repeats the browser flow later, when the stored token expires. For CI, export `OPENSHELL_OIDC_CLIENT_SECRET` with the `openshell-ci` secret and register the same way; no browser appears.

With the admin and user roles configured, protected calls like `openshell sandbox list` can work immediately. If you do see `not a member of workspace 'default'`, the error message names your subject ID and the exact command, and the admin role lets you resolve it yourself:

```shell
openshell workspace member add --workspace 'default' \
  --subject '<subject-id-from-the-error>' --role user
```

Workspace membership is per user: an admin runs this once for each user.

## Install SPIRE and the CSI driver

Skip this section if SPIRE already runs on the cluster, ZTWIM on RHOAI for example.

```shell
helm repo add spiffe https://spiffe.github.io/helm-charts-hardened
helm repo update

helm install spire-crds spiffe/spire-crds --version 0.5.0 -n spire --create-namespace

oc label ns spire pod-security.kubernetes.io/enforce=privileged \
  pod-security.kubernetes.io/audit=privileged \
  pod-security.kubernetes.io/warn=privileged --overwrite

helm install spire spiffe/spire --version 0.29.0 -n spire \
  --set global.openshift=true \
  --set global.spire.clusterName=openshift \
  --set global.spire.trustDomain=openshell.local
```

Install the CRDs chart first, then label the namespace before the server chart: the CSI driver needs privileged pod security, and the chart does not set the labels itself. Without them, admission rejects the install. `global.openshift=true` adds the `container_file_t` socket relabel init container OpenShift requires. A release stuck in `pending-upgrade`, or a `failed` release from a rejected install, recovers with `helm uninstall spire -n spire --no-hooks --wait` and a retry.

```shell
oc get pods -n spire
```

Expect the server, agents, CSI driver, and OIDC discovery provider Running.

## Register the supervisor identities

The registration selects supervisor pods by their `openshell.ai/boundary-role=supervisor` and `openshell.ai/managed-by=openshell` labels, and builds the identity from the `openshell.ai/sandbox-id` label. Supervisor pods on this chart carry exactly these labels. If your install labels them differently, adjust the selector to match what `oc -n openshell get pods --show-labels` shows.

```shell
oc apply -f - <<'EOF'
apiVersion: spire.spiffe.io/v1alpha1
kind: ClusterSPIFFEID
metadata:
  name: openshell-sandboxes
spec:
  className: spire-spire
  namespaceSelector:
    matchLabels:
      kubernetes.io/metadata.name: openshell
  podSelector:
    matchLabels:
      openshell.ai/boundary-role: supervisor
      openshell.ai/managed-by: openshell
  spiffeIDTemplate: 'spiffe://{{ .TrustDomain }}/ns/{{ .PodMeta.Namespace }}/sandbox/{{ index .PodMeta.Labels "openshell.ai/sandbox-id" }}/supervisor'
  ttl: 5m
  jwtTTL: 5m
EOF
```

`className: spire-spire` is required: the chart's controller-manager only reconciles registrations with that class, and silently ignores the resource without it. Each supervisor gets a distinct SPIFFE ID from its sandbox ID. Set `ttl` on the entry; the created entry reports a 300 second X509-SVID TTL. The `jwtTTL` field did not map on this install (the entry reports `JWT-SVID TTL: default`), and the zero JWT-TTL failure seen on earlier builds did not reproduce. If JWT-SVID requests fail with `PermissionDenied: no identity issued`, check the entry's JWT TTL first. Keep the selector narrow; a broad one issues identities to pods you did not intend.

## Enable the SPIFFE mount on the gateway

```shell
helm upgrade openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --version 0.1.7 \
  --namespace openshell \
  --reuse-values \
  --set server.providerTokenGrants.spiffe.enabled=true \
  --set server.providerTokenGrants.spiffe.workloadApiSocketPath=/spiffe-workload-api/spire-agent.sock
```

Check that the SPIRE CSI socket path in your cluster is `/spiffe-workload-api/spire-agent.sock` before running this.

## Verify a sandbox

Create the sandbox after enabling SPIFFE; supervisors created earlier do not receive the mount.

```shell
openshell sandbox create --name spiffe-test
```

Find the supervisor pod by its label and check the socket. The supervisor is the pod labeled `openshell.ai/boundary-role=supervisor`:

```shell
SUPERVISOR_POD=$(oc -n openshell get pods -l openshell.ai/boundary-role=supervisor \
  -o jsonpath='{.items[0].metadata.name}')
echo "$SUPERVISOR_POD"

oc -n openshell exec "$SUPERVISOR_POD" -- ls -l /spiffe-workload-api/
```

Expect `spire-agent.sock`. The supervisor should also carry the socket path in an environment variable:

```shell
oc -n openshell get pod "$SUPERVISOR_POD" -o json | \
  jq '[.spec.containers[].env[]? | select(.name == "OPENSHELL_PROVIDER_SPIFFE_WORKLOAD_API_SOCKET")]'
```

And the SPIRE server should hold a registration whose `k8s:pod-uid` selector matches the pod UID:

```shell
SANDBOX_ID=$(oc -n openshell get pod "$SUPERVISOR_POD" \
  -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-id}')

oc -n spire exec spire-server-0 -c spire-server -- \
  /opt/spire/bin/spire-server entry show -spiffeID "spiffe://openshell.local/ns/openshell/sandbox/${SANDBOX_ID}/supervisor"

oc -n openshell get pod "$SUPERVISOR_POD" -o jsonpath='{.metadata.uid}{"\n"}'
```

The upstream `ghcr.io/spiffe/spire-server` image is distroless with the binary at `/opt/spire/bin/spire-server`; adjust the path if your SPIRE install differs.

Do not patch CSI volumes into the `Sandbox` custom resource to work around a missing mount. OpenShell treats that as an unsupported external attachment and can reject the sandbox. Recreate the sandbox instead.

## Troubleshooting

- **`Unknown gateway` on a gateway that is registered and selected.** The CLI occasionally fails to resolve a registration that exists; `openshell gateway list` shows it. Retry the command, it succeeds on the second attempt.
- **OIDC discovery issuer mismatch (`http://` vs `https://`).** The Keycloak CR's hostname must be the full `https://` URL; see the note in "Create the Keycloak instance".
- **`invalid peer certificate: UnknownIssuer`.** The chart's private CA is missing from the registration; see the CA step in "Log in from the CLI".

## Known limitations

- The gateway validates RS256 only. RHBK signs realm tokens with RS256 by default, so this is not a problem in practice.
- The combined gateway topology predates the gateway-owned SPIFFE Broker API used by shared supervisors.

## Cleanup

```shell
helm uninstall spire -n spire
helm uninstall spire-crds -n spire
oc delete ns spire rhbk
```

Remove the test sandbox and provider through the CLI. Leave the Agent Sandbox operator and its CRDs alone.
