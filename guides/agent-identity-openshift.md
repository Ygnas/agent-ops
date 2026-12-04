# Agent identity with OpenShell on OpenShift

> **Midstream documentation.** Experimental, do not use in production.

[Get started with OpenShell on OpenShift](getting-started-openshell-openshift.md) leaves the gateway on mTLS with client certificates. This guide replaces that with OIDC login and adds a SPIFFE layer so sandbox workloads can prove their identity to external services:

```text
User or CI client
  └─ OIDC issuer → OIDC token → OpenShell gateway

Sandbox supervisor
  └─ gateway-issued session JWT → sandbox-scoped gateway RPCs

Sandbox workload
  └─ SPIRE Workload API → JWT-SVID → token exchange → short-lived provider token
```

Any OIDC issuer works if it advertises S256 PKCE and `client_credentials` and signs tokens with RS256, which is all the gateway accepts. The examples use the Red Hat build of Keycloak (RHBK). The cluster's own OAuth server does not qualify: OpenShift OAuth has no `client_credentials` grant, and the Kubernetes OIDC discovery document has no token endpoint.

That last hop, trading a JWT-SVID for a short-lived provider token, is not in a released OpenShell version yet. So this guide goes as far as it can today: registering the identities and proving the Workload API reaches the sandbox.

## Prerequisites

- The [getting-started guide](getting-started-openshell-openshift.md) completed through its status check.
- OpenShift 4.21 or later, with cluster-admin access. Validated on ROSA with OpenShift 4.21.4 and OpenShell chart 0.1.7.
- Permission to install operators from the Red Hat Operators catalog.
- The `jq` command-line tool, used by the realm setup helper.
- A test cluster and test credentials. Do not reuse production secrets.

Run all commands from a checkout of this repository on your local machine. Later sections reuse these variables, so set them in the shell you are working in:

```shell
DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
RHBK_ISSUER="https://rhbk-rhbk.${DOMAIN}/realms/openshell"
ROUTE_HOST="openshell-openshell.${DOMAIN}"
```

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

Keycloak needs an external database and a hostname. Do not use `dev-file`; it does not survive pod restarts. Deploy the repository's PostgreSQL manifest into `rhbk`:

```shell
sed 's/namespace: openshell/namespace: rhbk/g' common/postgresql.yaml | oc apply -f -
oc rollout status deployment/postgresql -n rhbk --timeout=180s
```

Then create the Keycloak instance pointing at it:

```shell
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

That Route uses the cluster's default ingress certificate. A publicly signed one, as on ROSA, needs nothing more. If yours is self-signed or privately signed, the gateway will not trust the issuer: put the CA chain in a ConfigMap under `ca.crt` and add `server.oidc.caConfigMapName` to the Helm command two sections down.

## Create the realm and clients

The `openshell` realm holds two clients:

| Client | Type | Flow | For |
|---|---|---|---|
| `openshell-cli` | public | Authorization Code with S256 PKCE, loopback redirect for the CLI callback | users logging in from a browser |
| `openshell-ci` | confidential, with a service account | `client_credentials` | CI, no browser |

Plus two realm roles, `openshell-user` and `openshell-admin`, which the gateway later reads from `realm_access.roles`, and a test user holding both.

Both clients also need an audience mapper that adds `openshell-cli` to the token's `aud`. Without it Keycloak issues browser-flow tokens with `aud=account`, and the gateway rejects them with `invalid token: InvalidAudience`.

Click this through the Keycloak admin console, or run the helper:

```shell
./scripts/setup-rhbk-realm.sh
```

The helper takes its admin credentials from the operator-generated `rhbk-initial-admin` Secret, skips objects that already exist so it is safe to re-run, and finishes by checking that the realm's discovery document answers. The CI client secret it prints at the end is `OPENSHELL_OIDC_CLIENT_SECRET`.

## Point the gateway at the issuer

```shell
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
  --set server.oidc.userRole=openshell-user \
  --wait --timeout 5m
```

Both `server.tls.enableMtls=false` and an empty `clientCaSecretName` are required for HTTPS without client certificates. Keep the passthrough Route and server certificate from the getting-started guide. `adminRole` and `userRole` map the realm roles to gateway access; without them, no authenticated user can administer workspaces, and the first login dead-ends at workspace membership.

## Log in from the CLI

Register the gateway under a new name. `gateway add` will not overwrite the `openshift` registration the getting-started guide made, and that one stops working here anyway: now that the gateway requires OIDC, its client certificate authenticates nobody.

`gateway add` completes the OIDC login as part of registration, so this command opens a browser straight away. Sign in as the test user the helper created: `openshell-test` / `openshell-test`.

```shell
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

Then select the gateway and check the login:

```shell
openshell gateway select openshift-demo
openshell status
```

`openshell gateway login openshift-demo` repeats the browser flow later, when the stored token expires. With both roles assigned, protected calls like `openshell sandbox list` work right away.

From CI, export `OPENSHELL_OIDC_CLIENT_SECRET` with the `openshell-ci` secret the helper printed and register the same way; no browser appears.

On a machine without a browser, set `OPENSHELL_NO_BROWSER=1` before `gateway add` or `gateway login`. The CLI switches to the Device Authorization Grant, prints a code and a URL, and waits for you to approve the login from anywhere. The helper enables that grant on the `openshell-cli` client.

### If it doesn't work

`Unknown gateway` on a gateway that `openshell gateway list` shows: run the command again.

`Authenticated (OIDC; authorization denied)` from `openshell status`: expected for a user who holds only `openshell-user`, because the status probe calls an administrator-only method. The login itself is fine — `openshell whoami --output json` shows the real identity.

`not a member of workspace 'default'`: the error names your subject ID and the command that fixes it, and the admin role lets you run it yourself. Membership is per user, so an admin repeats this for each one.

```shell
openshell workspace member add --workspace 'default' \
  --subject '<subject-id-from-the-error>' --role user
```

## Install SPIRE and the CSI driver

Skip this section if SPIRE already runs on the cluster.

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

Order matters: CRDs chart first, then the namespace labels, then the server chart. The CSI driver needs privileged pod security and the chart does not set the labels itself, so admission rejects the install without them. `global.openshift=true` adds the `container_file_t` socket relabel init container OpenShift requires.

```shell
oc get pods -n spire
oc get csidriver csi.spiffe.io
```

Expect the server, agents, CSI driver, and OIDC discovery provider Running. The CSI driver must be registered under exactly that name: the gateway and the supervisors mount the Workload API socket through it.

## Register the supervisor identities

This registration picks out supervisor pods by their `openshell.ai/boundary-role=supervisor` and `openshell.ai/managed-by=openshell` labels, and gives each a SPIFFE ID of the form `spiffe://<trust-domain>/openshell/sandbox/<namespace>.<pod-name>.<sandbox-id>`. If your install labels supervisors differently, match the selector to what `oc -n openshell get pods --show-labels` shows for a running sandbox.

Namespace and pod name come from the pod itself; only the sandbox ID comes from a label. An ID built from the sandbox ID alone would be spoofable, since any pod copying the `openshell.ai/sandbox-id` label would get the same identity. The pod name binds it to one real pod.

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
  spiffeIDTemplate: 'spiffe://{{ .TrustDomain }}/openshell/sandbox/{{ .PodMeta.Namespace }}.{{ .PodMeta.Name }}.{{ index .PodMeta.Labels "openshell.ai/sandbox-id" }}'
  ttl: 5m
  jwtTTL: 5m
EOF
```

`className: spire-spire` is required. The chart's controller-manager only reconciles registrations carrying that class and silently ignores the resource without it.

`ttl` takes effect, but `jwtTTL` may not: the created entry can still report `JWT-SVID TTL: default`. If JWT-SVID requests fail with `PermissionDenied: no identity issued`, check the entry's JWT TTL first.

Keep the selector narrow; a broad one issues identities to pods you did not intend. A selector that is wrong fails quietly, because the chart installs a fallback registration, `spire-spire-default`, that catches any pod `openshell-sandboxes` misses and gives it a service-account identity shaped like `spiffe://<trust-domain>/ns/<namespace>/sa/<service-account>`. So if `entry show` answers with a `sa/`-shaped SPIFFE ID for a supervisor, compare its labels against the selector above.

## Enable the SPIFFE mount on the gateway

```shell
helm upgrade openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --version 0.1.7 \
  --namespace openshell \
  --reuse-values \
  --set server.providerTokenGrants.spiffe.enabled=true \
  --set server.providerTokenGrants.spiffe.workloadApiSocketPath=/spiffe-workload-api/spire-agent.sock \
  --wait --timeout 5m
```

The upgrade restarts the gateway. Once it is running again, check that the socket landed in the gateway pod, `openshell-0` on this chart, and that the configuration points at it:

```shell
oc -n openshell exec openshell-0 -- ls -l /spiffe-workload-api/

oc -n openshell exec openshell-0 -- \
  grep provider_spiffe_workload_api_socket_path /etc/openshell/gateway.toml
```

Expect `spire-agent.sock` in the directory, and `provider_spiffe_workload_api_socket_path = "/spiffe-workload-api/spire-agent.sock"` from the grep. If the directory is empty, your SPIRE install puts the CSI socket somewhere else; find the real path and re-run the upgrade with it.

## Verify a sandbox

Create the sandbox after enabling SPIFFE; supervisors created earlier do not receive the mount.

```shell
openshell sandbox create --name spiffe-test
```

Find the supervisor pod by its label and check that the socket reached it too:

```shell
SUPERVISOR_POD=$(oc -n openshell get pods -l openshell.ai/boundary-role=supervisor \
  -o jsonpath='{.items[0].metadata.name}')
echo "$SUPERVISOR_POD"

oc -n openshell exec "$SUPERVISOR_POD" -- ls -l /spiffe-workload-api/
```

The supervisor should also carry the socket path in an environment variable:

```shell
oc -n openshell get pod "$SUPERVISOR_POD" -o json | \
  jq '[.spec.containers[].env[]? | select(.name == "OPENSHELL_PROVIDER_SPIFFE_WORKLOAD_API_SOCKET")]'
```

And the SPIRE server should hold a registration for that pod, with a `k8s:pod-uid` selector equal to the UID the last command prints:

```shell
SANDBOX_ID=$(oc -n openshell get pod "$SUPERVISOR_POD" \
  -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-id}')

oc -n spire exec spire-server-0 -c spire-server -- \
  /opt/spire/bin/spire-server entry show \
  -spiffeID "spiffe://openshell.local/openshell/sandbox/openshell.${SUPERVISOR_POD}.${SANDBOX_ID}"

oc -n openshell get pod "$SUPERVISOR_POD" -o jsonpath='{.metadata.uid}{"\n"}'
```

`Found 0 entries` means the supervisor's labels do not match the `ClusterSPIFFEID` selector. The upstream `ghcr.io/spiffe/spire-server` image is distroless with the binary at `/opt/spire/bin/spire-server`; adjust the path if your SPIRE install differs.

Do not patch CSI volumes into the `Sandbox` custom resource to work around a missing mount. OpenShell treats that as an unsupported external attachment and can reject the sandbox. Recreate the sandbox instead.

## Cleanup

```shell
openshell sandbox delete spiffe-test

helm uninstall spire -n spire
helm uninstall spire-crds -n spire
oc delete ns spire rhbk

rm -rf "${XDG_CONFIG_HOME:-$HOME/.config}/openshell/gateways/openshift-demo"
```

The last line removes the local registration and its CA file. Leave the Agent Sandbox operator and its CRDs alone.
