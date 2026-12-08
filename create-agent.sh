#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Create and deploy a dedicated Codex Agent on an existing OCE installation.
# This script is CLI-only; it does not use the OCE web console.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

AGENT_NAME="${AGENT_NAME:-codex}"
SKIP_ROUTING=0
CHAT=0
REDEPLOY=0

usage() {
  cat <<'USAGE'
Usage: create-agent.sh [options]

Options:
  --agent-name NAME   Agent display name (default: codex)
  --skip-routing      Skip private Envoy routing setup
  --chat              Send one test chat turn after deployment
  --redeploy          Deploy a new revision even if one already exists
  -h, --help          Show this help

Environment:
  OCE_REPO             openclaw-enterprise checkout
  OCC_INPUT_DIRECTORY  Private OCE input directory
  OCC_NAMESPACE        OCC Namespace ID
  OCC_URL              OCC API base URL
  OCC_SERVICE_KEY_FILE OCC service key JSON file
  OPENAI_API_KEY       OpenAI API key; read from secrets.env, the environment,
                       or an interactive prompt
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent-name)
      [[ $# -ge 2 ]] || { echo '--agent-name requires a value' >&2; exit 2; }
      AGENT_NAME="$2"
      shift 2
      ;;
    --skip-routing)
      SKIP_ROUTING=1
      shift
      ;;
    --chat)
      CHAT=1
      shift
      ;;
    --redeploy)
      REDEPLOY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

log() {
  printf '\n==> %s\n' "$*" >&2
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

ensure_brew() {
  if ! command -v brew >/dev/null 2>&1; then
    log 'Homebrew is required. Installing Homebrew...'
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
  command -v brew >/dev/null 2>&1 || fail 'Homebrew installation did not complete.'
}

ensure_command_or_formula() {
  local command="$1"
  local formula="$2"
  if ! command -v "$command" >/dev/null 2>&1; then
    log "Installing missing command '${command}' with Homebrew formula '${formula}'"
    brew install "$formula"
  fi
}

write_state() {
  cat > "$STATE_FILE" <<STATE
AGENT_NAME="$AGENT_NAME"
OCC_NAMESPACE="$OCC_NAMESPACE"
SOURCE_ID="${SOURCE_ID:-}"
CONFIGURATION_ID="${CONFIGURATION_ID:-}"
AGENT_ID="${AGENT_ID:-}"
AGENT_PRINCIPAL="${AGENT_PRINCIPAL:-}"
AGENT_SA="${AGENT_SA:-}"
GATEWAY_SA="${GATEWAY_SA:-}"
ROLE_ID="${ROLE_ID:-}"
ACCESS_BINDING_ID="${ACCESS_BINDING_ID:-}"
DEPLOYMENT_ID="${DEPLOYMENT_ID:-}"
ROUTING_CONFIGURED="${ROUTING_CONFIGURED:-0}"
STATE
  chmod 600 "$STATE_FILE"
}

[[ "$(uname -s)" == "Darwin" ]] || fail 'This script currently targets macOS.'

log 'Checking and installing required tools...'
ensure_brew
ensure_command_or_formula git git
ensure_command_or_formula oc openshift-cli
ensure_command_or_formula helm helm
ensure_command_or_formula jq jq
ensure_command_or_formula yq yq
ensure_command_or_formula python3 python
ensure_command_or_formula curl curl
ensure_command_or_formula envsubst gettext
ensure_command_or_formula mise mise

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-oce-env.sh"
load_oce_environment

OCE_REPO="${OCE_REPO:-$SCRIPT_DIR/../openclaw-enterprise}"
OCC_INPUT_DIRECTORY="${OCC_INPUT_DIRECTORY:-$HOME/.local/state/openclaw-enterprise/$CLUSTER_NAME}"
OCC_URL="${OCC_URL:-}"
OCC_NAMESPACE="${OCC_NAMESPACE:-}"
OCC_SERVICE_KEY_FILE="${OCC_SERVICE_KEY_FILE:-$OCC_INPUT_DIRECTORY/initial-admin-service-key.json}"
install -d -m 700 "$OCC_INPUT_DIRECTORY/agents"
[[ -d "$OCE_REPO/.git" ]] || fail "OCE repository not found: $OCE_REPO"
[[ -n "$OCC_NAMESPACE" ]] || fail 'OCC_NAMESPACE is required. Source oce.env or set it explicitly.'
[[ -f "$OCC_SERVICE_KEY_FILE" ]] || fail "OCC service key file not found: $OCC_SERVICE_KEY_FILE"

export OCE_REPO
export OCC_INPUT_DIRECTORY
export OCC_URL
export OCC_NAMESPACE
export OCC_SERVICE_KEY_FILE

REQUESTED_AGENT_NAME="$AGENT_NAME"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-agent-state.sh"
STATE_FILE="$(agent_state_file "$AGENT_NAME")"
if [[ -f "$STATE_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090,SC1091
  source "$STATE_FILE"
  set +a
  [[ "${AGENT_NAME:-}" == "$REQUESTED_AGENT_NAME" ]] ||
    fail "State is for '${AGENT_NAME:-unknown}'. Use --agent-name '$AGENT_NAME', or delete that Agent and its state before creating '$REQUESTED_AGENT_NAME'."
fi

cd "$OCE_REPO"

log 'Activating pinned repository tools...'
eval "$(mise activate bash)"
mise install

log 'Building the occ CLI...'
export OCE_CHECKOUT="$OCE_REPO"
deploy/rhoai/scripts/build-occ
OCC_BIN="$OCE_REPO/deploy/rhoai/bin/occ"

occ_cli() {
  "$OCC_BIN" \
    --namespace "$OCC_NAMESPACE" \
    --url "$OCC_URL" \
    --service-key-file "$OCC_SERVICE_KEY_FILE" \
    "$@"
}

print_expired_auth_instructions() {
  cat <<'AUTH'
Your OpenShift session or the credentials used to retrieve it expired.

Refresh them with your own credentials, in this order:

  kinit <your-kerberos-principal>

  export $(rh-aws-saml-login <your-aws-role-name> --output env)

  aws sts get-caller-identity

  rosa login --use-auth-code

  rosa describe admin -c <your-cluster-name>

  oc login <your-cluster-api-url> --username cluster-admin

Notes:
- Use the password printed by 'rosa describe admin'.
- Do not share that password or the OCE bootstrap service key.
- You do not need 'rosa delete admin' unless you intentionally reset it.
AUTH
}

log 'Checking OpenShift login...'
if ! oc whoami >/dev/null 2>&1; then
  print_expired_auth_instructions
  fail 'You are not logged in to OpenShift.'
fi
CURRENT_CONTEXT="$(oc config current-context)"
[[ "$CURRENT_CONTEXT" == *"$CLUSTER_NAME"* ]] ||
  fail "The selected OpenShift context does not contain '$CLUSTER_NAME': $CURRENT_CONTEXT"

log 'Checking the OCE control plane...'
oc -n openclaw-system get deployment/openclaw-enterprise-api >/dev/null
occ_cli installation get >/dev/null

if [[ "$SKIP_ROUTING" -ne 1 && "${ROUTING_CONFIGURED:-0}" != "1" ]]; then
  log 'Installing private Agent routing...'

  export ENVOY_CHARTS="$OCC_INPUT_DIRECTORY/envoy-charts"
  install -d -m 700 "$ENVOY_CHARTS"

  helm pull oci://docker.io/envoyproxy/gateway-crds-helm \
    --version v1.7.5 \
    --destination "$ENVOY_CHARTS" \
    >"$ENVOY_CHARTS/gateway-crds.pull" 2>&1

  helm pull oci://docker.io/envoyproxy/gateway-helm \
    --version v1.7.5 \
    --destination "$ENVOY_CHARTS" \
    >"$ENVOY_CHARTS/gateway.pull" 2>&1

  test "$(sed -n 's/^Digest: //p' "$ENVOY_CHARTS/gateway-crds.pull")" = \
    'sha256:f952368c9543948a9637178ddf37d0f90fda2560e4e0f54b3489b700a7b817fd'
  test "$(sed -n 's/^Digest: //p' "$ENVOY_CHARTS/gateway.pull")" = \
    'sha256:94a3efa254e19731a0e8093f563221c98f34d102b8fcfaf5cc37dd2f3e52739d'

  oc create namespace envoy-gateway-system \
    --dry-run=client -o yaml | oc apply -f -

  oc apply -f deploy/rhoai/manifests/openshift/base/routing/envoy-controller-scc-rbac.yaml

  helm template eg-crds \
    "$ENVOY_CHARTS/gateway-crds-helm-v1.7.5.tgz" \
    --set crds.gatewayAPI.enabled=false \
    --set crds.envoyGateway.enabled=true \
    > "$OCC_INPUT_DIRECTORY/envoy-gateway-crds.yaml"

  oc apply --server-side \
    -f "$OCC_INPUT_DIRECTORY/envoy-gateway-crds.yaml"

  helm upgrade --install eg \
    "$ENVOY_CHARTS/gateway-helm-v1.7.5.tgz" \
    -n envoy-gateway-system \
    --skip-crds \
    --wait \
    --timeout 7m

  oc apply -f deploy/rhoai/manifests/openshift/base/routing/envoy-gateway-class.yaml

  test -e "$OCC_INPUT_DIRECTORY/gateway-api-key" ||
    (umask 077;
     python3 -c 'import secrets; print(secrets.token_hex(32), end="")' \
       > "$OCC_INPUT_DIRECTORY/gateway-api-key")

  oc -n openclaw-system create secret generic occ-private-gateway-key \
    --from-file=occ="$OCC_INPUT_DIRECTORY/gateway-api-key" \
    --dry-run=client -o yaml | oc apply -f -

  CLUSTER_DNS_DOMAIN="$(
    oc -n openclaw-system exec deployment/openclaw-enterprise-api -- \
      cat /etc/resolv.conf |
      awk '/^search / {
        for (i = 2; i <= NF; i++)
          if ($i ~ /^svc[.]/) {
            sub(/^svc[.]/, "", $i)
            print $i
            exit
          }
      }'
  )"
  export CLUSTER_DNS_DOMAIN

  ENVOY_SERVICE="occ-gateway-$(
    printf '%s' 'openclaw-system/oce-agent-gateways' |
    shasum -a 256 |
    cut -c1-12
  )"
  export ENVOY_SERVICE

  export PRIVATE_GATEWAY_HOST="$ENVOY_SERVICE.envoy-gateway-system.svc.$CLUSTER_DNS_DOMAIN"

  yq -i '.gatewayRouting.enabled = true |
    .gatewayRouting.gatewayClassName = "eg" |
    .gatewayRouting.private.apiKeySecretName = "occ-private-gateway-key" |
    .gatewayRouting.private.hostname = strenv(PRIVATE_GATEWAY_HOST)' \
    "$OCC_INPUT_DIRECTORY/values.yaml"

  # The Helm pre-upgrade Installation check composes chart-provided Gateway
  # routing with the mounted Installation. Remove the direct gateway client
  # peer before upgrading, or startup rejects the old Installation.
  POD_NETWORK_CIDR="$(
    oc get network.config.openshift.io cluster \
      -o jsonpath='{.spec.clusterNetwork[0].cidr}'
  )"
  export POD_NETWORK_CIDR

  yq -i 'del(.drivers.compute.configuration.network.gatewayClients) |
    .drivers.compute.configuration.network.gatewayTrustedProxyCidrs = [strenv(POD_NETWORK_CIDR)]' \
    "$OCC_INPUT_DIRECTORY/installation.yaml"
  # Current OCE requires an explicit Credential Proxy paired with the OpenShell
  # Sandbox for managed static model credentials.
  yq -i '.drivers.credential_proxy.id = .drivers.sandbox.id |
    .drivers.credential_proxy.implementation = "openshell"' \
    "$OCC_INPUT_DIRECTORY/installation.yaml"

  helm template oce \
    "$OCE_REPO/deploy/helm/openclaw-enterprise" \
    --namespace openclaw-system \
    -f "$OCC_INPUT_DIRECTORY/values.yaml" \
    --show-only templates/deployments.yaml \
    > "$OCC_INPUT_DIRECTORY/oce-gateway-routing-rendered.yaml"

  OCC_CHART_GATEWAY_ROUTING="$(
    awk '
      /name: OCC_CHART_GATEWAY_ROUTING/ {
        if ((getline line) > 0) {
          sub(/^[[:space:]]*value: "/, "", line)
          sub(/"$/, "", line)
          gsub(/\\"/, "\"", line)
          print line
          exit
        }
      }
    ' "$OCC_INPUT_DIRECTORY/oce-gateway-routing-rendered.yaml"
  )"
  export OCC_CHART_GATEWAY_ROUTING

  node --input-type=module -e '
    import { loadInstallationConfiguration } from "./apps/controller/src/composition/installation-config.ts";
    await loadInstallationConfiguration({
      mode: "production",
      environment: { ...process.env, OCC_CONFIG_PATH: process.argv[1] },
    });
    console.log("Installation configuration valid");
  ' "$OCC_INPUT_DIRECTORY/installation.yaml"

  oc -n openclaw-system create secret generic occ-installation-startup \
    --from-file=installation.yaml="$OCC_INPUT_DIRECTORY/installation.yaml" \
    --dry-run=client -o json |
    jq '{data:.data}' |
    oc -n openclaw-system patch secret occ-installation-startup \
      --type=merge \
      --patch-file=/dev/stdin

  helm upgrade --install oce \
    "$OCE_REPO/deploy/helm/openclaw-enterprise" \
    --namespace openclaw-system \
    -f "$OCC_INPUT_DIRECTORY/values.yaml" \
    --take-ownership \
    --wait \
    --timeout 7m

  ENVOY_DEPLOY=""
  for _ in $(seq 1 60); do
    ENVOY_DEPLOY="$(
      oc -n envoy-gateway-system get deployments \
        -l gateway.envoyproxy.io/owning-gateway-namespace=openclaw-system \
        -o jsonpath='{.items[0].metadata.name}'
    )"
    [[ -n "$ENVOY_DEPLOY" ]] && break
    sleep 2
  done
  [[ -n "$ENVOY_DEPLOY" ]] || fail 'Timed out waiting for the Envoy data-plane Deployment.'
  export ENVOY_DEPLOY

  ENVOY_SA="$(
    oc -n envoy-gateway-system get deployment "$ENVOY_DEPLOY" \
      -o jsonpath='{.spec.template.spec.serviceAccountName}'
  )"
  export ENVOY_SA

  oc -n envoy-gateway-system create rolebinding eg-private-dataplane-nonroot \
    --role=eg-nonroot-v2 \
    --serviceaccount="envoy-gateway-system:$ENVOY_SA" \
    --dry-run=client -o yaml | oc apply -f -

  oc -n envoy-gateway-system rollout status \
    deployment/"$ENVOY_DEPLOY" \
    --timeout=3m

  oc apply -f deploy/rhoai/manifests/openshift/base/routing/openshell-managed-supervisor-ingress.yaml

  oc -n openclaw-system rollout restart \
    deployment/openclaw-enterprise-api \
    deployment/openclaw-enterprise-worker

  oc -n openclaw-system rollout status \
    deployment/openclaw-enterprise-api \
    --timeout=4m

  oc -n openclaw-system rollout status \
    deployment/openclaw-enterprise-worker \
    --timeout=4m

  ROUTING_CONFIGURED=1
  write_state
else
  log 'Private Agent routing is already configured or was skipped.'
fi

log 'Selecting the tenant Namespace...'
TENANT_NAMESPACE="$(
  oc get namespaces \
    -l "openclaw.dev/namespace=$OCC_NAMESPACE" \
    -o json |
  jq -er '.items | if length == 1 then .[0].metadata.name
           else error("expected one tenant namespace") end'
)"

export GATEWAY_NAMESPACE="$TENANT_NAMESPACE"

occ_cli namespace get "$OCC_NAMESPACE" >/dev/null

ROUTING_LABEL="$(
  oc -n openclaw-system get gateway oce-agent-gateways -o json |
  jq -er '.spec.listeners[] |
          select(.name == "https") |
          .allowedRoutes.namespaces.selector.matchLabels["openclaw-enterprise.io/gateway"]'
)"

oc label namespace "$TENANT_NAMESPACE" \
  "openclaw-enterprise.io/gateway=$ROUTING_LABEL" \
  --overwrite

# Existing ready Namespaces do not automatically reconcile their ingress policy
# when private Gateway routing is enabled later. Patch the tenant policy so Envoy
# can reach the Agent Gateway on the Compute gateway port.
oc -n "$TENANT_NAMESPACE" patch networkpolicy allow-gateway-ingress \
  --type=merge \
  -p '{
    "spec": {
      "ingress": [
        {
          "from": [
            {
              "namespaceSelector": {
                "matchLabels": {
                  "kubernetes.io/metadata.name": "envoy-gateway-system"
                }
              },
              "podSelector": {
                "matchLabels": {
                  "gateway.envoyproxy.io/owning-gateway-namespace": "openclaw-system",
                  "gateway.envoyproxy.io/owning-gateway-name": "oce-agent-gateways"
                }
              }
            }
          ],
          "ports": [
            {
              "protocol": "TCP",
              "port": 8080
            }
          ]
        }
      ]
    }
  }'

if [[ -z "${SOURCE_ID:-}" ]]; then
  log 'Registering the OpenAI credential source...'
  [[ "${OPENAI_API_KEY:-}" != replace-with-* ]] || OPENAI_API_KEY=''
  if [[ -z "${OPENAI_API_KEY:-}" ]]; then
    [[ -t 0 ]] || fail 'OPENAI_API_KEY is required. Set it in secrets.env or the environment.'
    read -r -s -p 'OpenAI API key: ' OPENAI_API_KEY
    printf '\n' >&2
  fi
  [[ -n "$OPENAI_API_KEY" ]] || fail 'OPENAI_API_KEY cannot be empty.'

  printf '%s' "$OPENAI_API_KEY" |
  jq -Rs --arg name "$AGENT_NAME-openai" '{
    name: $name,
    type: "static",
    config: {provider_preset: "openai"},
    secret: gsub("\n"; "")
  }' > "$OCC_INPUT_DIRECTORY/credential-source.json"

  unset OPENAI_API_KEY

  SOURCE_ID="$(
    occ_cli credential-source create \
      --file "$OCC_INPUT_DIRECTORY/credential-source.json" \
      -o json |
    jq -r .id
  )"

  rm -f "$OCC_INPUT_DIRECTORY/credential-source.json"
  [[ -n "$SOURCE_ID" && "$SOURCE_ID" != null ]] ||
    fail 'Failed to create the OpenAI credential source.'
  write_state
else
  log 'Using the existing OpenAI credential source.'
fi

if [[ -z "${CONFIGURATION_ID:-}" ]]; then
  log 'Creating the Agent Configuration...'
  CONFIGURATION_FILE=deploy/rhoai/manifests/openshift/codex-luna-configuration.json

  jq --arg name "$AGENT_NAME" '
    .values.agents.entries.main.name = $name |
    .values.agents.entries.main.identity.name = $name
  ' "$CONFIGURATION_FILE" > "$OCC_INPUT_DIRECTORY/named-configuration.json"

  CONFIGURATION_ID="$(
    occ_cli configuration create \
      --file "$OCC_INPUT_DIRECTORY/named-configuration.json" \
      -o json |
    jq -r .id
  )"

  [[ -n "$CONFIGURATION_ID" && "$CONFIGURATION_ID" != null ]] ||
    fail 'Failed to create Configuration.'
  write_state
else
  log 'Using the existing Agent Configuration.'
fi

if [[ -z "${AGENT_ID:-}" ]]; then
  log 'Creating the Agent...'
  jq -n \
    --arg name "$AGENT_NAME" \
    --arg configuration "$CONFIGURATION_ID" \
    --arg source "$SOURCE_ID" '{
      name: $name,
      configurationId: $configuration,
      executionMode: "dedicated",
      harnessAuth: {
        method: "credential_source",
        sourceId: $source
      },
      credentialSources: [{sourceId: $source}]
    }' > "$OCC_INPUT_DIRECTORY/agent.json"

  occ_cli agent create \
    --file "$OCC_INPUT_DIRECTORY/agent.json" \
    -o json > "$OCC_INPUT_DIRECTORY/agent-response.json"

  AGENT_ID="$(jq -r .id "$OCC_INPUT_DIRECTORY/agent-response.json")"
  AGENT_PRINCIPAL="$(jq -r .servicePrincipalId "$OCC_INPUT_DIRECTORY/agent-response.json")"
  AGENT_SA="agent-$(printf '%s' "$AGENT_ID" | shasum -a 256 | awk '{print substr($1,1,12)}')"
  GATEWAY_SA="gateway-${AGENT_SA#agent-}"

  [[ -n "$AGENT_ID" && "$AGENT_ID" != null ]] || fail 'Failed to create Agent.'
  write_state
else
  AGENT_SA="agent-$(printf '%s' "$AGENT_ID" | shasum -a 256 | awk '{print substr($1,1,12)}')"
  GATEWAY_SA="gateway-${AGENT_SA#agent-}"
  log 'Using the existing Agent.'
fi

if [[ -z "${ROLE_ID:-}" ]]; then
  log 'Creating the credential-source IAM role...'
  jq -n '{
    name: "Use an OpenShell credential source",
    permissions: [{
      action: "operate",
      resourceKind: "credential_source"
    }]
  }' > "$OCC_INPUT_DIRECTORY/credential-source-role.json"

  ROLE_ID="$(
    occ_cli iam role create \
      --file "$OCC_INPUT_DIRECTORY/credential-source-role.json" \
      -o json |
    jq -r .id
  )"

  [[ -n "$ROLE_ID" && "$ROLE_ID" != null ]] || fail 'Failed to create IAM role.'
  write_state
else
  log 'Using the existing IAM role.'
fi

log 'Binding the Agent to its credential source...'
jq -n \
  --arg principal "$AGENT_PRINCIPAL" \
  --arg role "$ROLE_ID" \
  --arg source "$SOURCE_ID" '{
    subjectKind: "identity",
    subjectId: $principal,
    roleId: $role,
    resourceKind: "credential_source",
    resourceId: $source
  }' > "$OCC_INPUT_DIRECTORY/credential-source-binding.json"

if [[ -z "${ACCESS_BINDING_ID:-}" ]]; then
  ACCESS_BINDING_ID="$(
    occ_cli iam access-binding create \
      --file "$OCC_INPUT_DIRECTORY/credential-source-binding.json" \
      -o json |
    jq -r .id
  )"
  [[ -n "$ACCESS_BINDING_ID" && "$ACCESS_BINDING_ID" != null ]] ||
    fail 'Failed to create the Agent credential-source access binding.'
  write_state
else
  log 'Using the existing Agent credential-source access binding.'
fi

GATEWAY_MANAGED_MODE="$(
  occ_cli agent get "$AGENT_ID" -o json |
  jq -r '.gatewayManagedMode'
)"

if [[ "$GATEWAY_MANAGED_MODE" == "true" ]]; then
  log 'Skipping Agent network policy additions because gateway-managed protected execution owns model egress.'
else
  log 'Configuring model egress...'
  CODEX_BINARY='/app/node_modules/openclaw/node_modules/.pnpm/@openai+codex@0.164.0-linux-x64/node_modules/@openai/codex/vendor/x86_64-unknown-linux-musl/bin/codex'

  occ_cli agent policy editing "$AGENT_ID" --enabled=true

  POLICY_VERSION="$(
    occ_cli agent policy get "$AGENT_ID" -o json |
    jq -er .policy.version
  )"

  jq -n \
    --argjson version "$POLICY_VERSION" \
    --arg binary "$CODEX_BINARY" '{
      expectedVersion: $version,
      additions: [{
        id: "model-egress",
        binary: $binary,
        host: "api.openai.com",
        ports: [{from: 443, to: 443}]
      }]
    }' > "$OCC_INPUT_DIRECTORY/model-egress.json"

  occ_cli agent policy update "$AGENT_ID" \
    --file "$OCC_INPUT_DIRECTORY/model-egress.json"
fi

log 'Admitting the Agent Gateway...'
oc -n "$GATEWAY_NAMESPACE" create role oce-fixed-uid-1000-agent-gateway \
  --verb=use \
  --resource=securitycontextconstraints.security.openshift.io \
  --resource-name=oce-fixed-uid-1000 \
  --dry-run=client -o yaml | oc apply -f -

oc -n "$GATEWAY_NAMESPACE" create rolebinding "oce-fixed-uid-1000-$GATEWAY_SA" \
  --role=oce-fixed-uid-1000-agent-gateway \
  --serviceaccount="$GATEWAY_NAMESPACE:$GATEWAY_SA" \
  --dry-run=client -o yaml | oc apply -f -

oc auth can-i use scc/oce-fixed-uid-1000 \
  -n "$GATEWAY_NAMESPACE" \
  --as="system:serviceaccount:$GATEWAY_NAMESPACE:$GATEWAY_SA" |
  grep -qx yes ||
  fail 'The Agent Gateway cannot use oce-fixed-uid-1000.'

oc -n openclaw-system create rolebinding "oce-runtime-pull-${AGENT_SA#agent-}" \
  --clusterrole=system:image-puller \
  --serviceaccount="$GATEWAY_NAMESPACE:$GATEWAY_SA" \
  --dry-run=client -o yaml | oc apply -f -

if [[ -n "${DEPLOYMENT_ID:-}" && "$REDEPLOY" -ne 1 ]]; then
  EXISTING_DEPLOYMENT_STATUS="$(
    occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID" -o json |
    jq -r .status
  )"
  if [[ "$EXISTING_DEPLOYMENT_STATUS" == "failed" ]]; then
    log 'The existing Agent deployment failed. Deploying a new revision...'
    REDEPLOY=1
  fi
fi

if [[ -z "${DEPLOYMENT_ID:-}" || "$REDEPLOY" -eq 1 ]]; then
  AGENT_STATE="$(
    occ_cli agent get "$AGENT_ID" -o json
  )"
  ACTIVE_REVISION_ID="$(
    jq -r '.activeRevisionId // empty' <<<"$AGENT_STATE"
  )"
  DESIRED_RUNTIME_STATE="$(
    jq -r '.desiredRuntimeState // empty' <<<"$AGENT_STATE"
  )"

  if [[ -n "$ACTIVE_REVISION_ID" ]]; then
    log 'Stopping the active managed-credential revision before redeploy...'
    occ_cli agent stop "$AGENT_ID"

    STOPPED=false
    for _ in $(seq 1 120); do
      AGENT_STATE="$(
        occ_cli agent get "$AGENT_ID" -o json
      )"
      ACTIVE_REVISION_ID="$(
        jq -r '.activeRevisionId // empty' <<<"$AGENT_STATE"
      )"
      DESIRED_RUNTIME_STATE="$(
        jq -r '.desiredRuntimeState // empty' <<<"$AGENT_STATE"
      )"

      if [[ -z "$ACTIVE_REVISION_ID" && "$DESIRED_RUNTIME_STATE" == "stopped" ]]; then
        STOPPED=true
        break
      fi
      sleep 5
    done

    if [[ "$STOPPED" != true ]]; then
      log 'Agent did not finish stopping. Current Agent state:'
      printf '%s\n' "$AGENT_STATE"
      fail 'Timed out stopping the active managed-credential revision.'
    fi
  fi

  log 'Deploying the Agent...'
  DEPLOYMENT_ID="$(
    occ_cli agent deploy "$AGENT_ID" -o json |
    jq -r .id
  )"

  [[ -n "$DEPLOYMENT_ID" && "$DEPLOYMENT_ID" != null ]] ||
    fail 'Failed to deploy the Agent.'
  write_state
else
  log 'Using the existing Agent deployment.'
fi

log 'Waiting for the OpenShell-managed workspace Namespace...'
WORKSPACE_NAMESPACE=""
for _ in $(seq 1 300); do
  WORKSPACE_NAMESPACE="$(
    oc get namespaces \
      -l 'openshell.ai/managed-by=openshell,openshell.ai/gateway-id=openshell-gateway,openshell.ai/sandbox-workspace='"$TENANT_NAMESPACE" \
      -o json |
    jq -r '.items | if length == 1 then .[0].metadata.name else "" end'
  )"
  [[ -n "$WORKSPACE_NAMESPACE" ]] && break
  sleep 3
done

if [[ -z "$WORKSPACE_NAMESPACE" ]]; then
  log 'Workspace Namespace was not found. Current Agent deployment status:'
  occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID" || true
  log 'Agent runtime status:'
  occ_cli agent runtime "$AGENT_ID" --revision "$DEPLOYMENT_ID" || true
  log 'Agent logs:'
  occ_cli agent logs "$AGENT_ID" || true
  fail 'Timed out waiting for the OpenShell-managed workspace Namespace.'
fi

log "Granting runtime image pull in workspace Namespace '${WORKSPACE_NAMESPACE}'..."
oc -n openclaw-system create rolebinding \
  "oce-runtime-pull-sandbox-${AGENT_SA#agent-}" \
  --clusterrole=system:image-puller \
  --serviceaccount="$WORKSPACE_NAMESPACE:openshell-sandbox" \
  --dry-run=client -o yaml | oc apply -f -

log 'Waiting for the Agent deployment to succeed...'
for _ in $(seq 1 120); do
  STATUS="$(
    occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID" -o json |
    jq -r .status
  )"

  if [[ "$STATUS" == "succeeded" ]]; then
    break
  fi

  if [[ "$STATUS" == "failed" ]]; then
    occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID"
    fail 'Agent deployment failed.'
  fi

  sleep 5
done

[[ "${STATUS:-}" == "succeeded" ]] || fail 'Timed out waiting for the Agent deployment to succeed.'

log 'Agent created and deployed successfully.'
printf '  Agent:       %s\n' "$AGENT_NAME"
printf '  Agent ID:    %s\n' "$AGENT_ID"
printf '  Revision:    %s\n' "$DEPLOYMENT_ID"
printf '  Namespace:   %s\n' "$OCC_NAMESPACE"
printf '  State file:  %s\n' "$STATE_FILE"

if [[ "$CHAT" -eq 1 ]]; then
  log 'Sending one test chat turn...'
  "$SCRIPT_DIR/chat-test.sh" \
    --agent "$AGENT_NAME" \
    'Reply with exactly: OK'
else
  log 'To send a CLI chat turn, run:'
  printf './chat-test.sh --agent %q\n' "$AGENT_NAME"
fi
