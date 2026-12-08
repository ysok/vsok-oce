#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_NAME="${AGENT_NAME:-enmaas}"
MODEL_NAME="${MODEL_NAME:-gpt-6-luna}"
CHAT=0
REDEPLOY=0

usage() {
  cat <<'USAGE'
Usage: create-enmaas-agent.sh [options]

Options:
  --agent-name NAME   Agent display name (default: enmaas)
  --model NAME        EnMaaS model ID (default: gpt-6-luna)
  --chat              Send one test chat turn after deployment
  --redeploy          Stop and replace the active revision
  -h, --help          Show this help

Environment:
  ENMAAS_KEY           EnMaaS API key; read from secrets.env, the environment,
                       or an interactive prompt
  ENMAAS_BASE_URL      Required EnMaaS/OpenAI-compatible base URL
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent-name) AGENT_NAME="${2:?}"; shift 2 ;;
    --model) MODEL_NAME="${2:?}"; shift 2 ;;
    --chat) CHAT=1; shift ;;
    --redeploy) REDEPLOY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log() { printf '\n==> %s\n' "$*" >&2; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
for command in oc helm jq curl shasum; do
  command -v "$command" >/dev/null 2>&1 || fail "Required command not found: $command"
done

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-oce-env.sh"
load_oce_environment
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-agent-state.sh"
STATE_FILE="$(agent_state_file "$AGENT_NAME")"
REQUESTED_AGENT_NAME="$AGENT_NAME"
# shellcheck disable=SC1090
[[ ! -f "$STATE_FILE" ]] || source "$STATE_FILE"
[[ "${AGENT_NAME:-}" == "$REQUESTED_AGENT_NAME" ]] ||
  fail "State file is for '${AGENT_NAME:-unknown}', expected '$REQUESTED_AGENT_NAME'."
AGENT_NAME="$REQUESTED_AGENT_NAME"

ENMAAS_BASE_URL="${ENMAAS_BASE_URL:-}"
ENMAAS_HOST="${ENMAAS_BASE_URL#*://}"; ENMAAS_HOST="${ENMAAS_HOST%%/*}"
ENMAAS_PATH="${ENMAAS_BASE_URL#*://"$ENMAAS_HOST"}"; [[ -n "$ENMAAS_PATH" ]] || ENMAAS_PATH='/v1'
ENMAAS_RESPONSE_PATH="$ENMAAS_PATH/responses"
[[ -n "$ENMAAS_BASE_URL" ]] ||
  fail 'ENMAAS_BASE_URL is required. Set it in config.env or the environment.'
[[ "$ENMAAS_BASE_URL" == https://* ]] ||
  fail 'ENMAAS_BASE_URL must use HTTPS.'
[[ "$ENMAAS_PATH" == /v1* ]] ||
  fail 'ENMAAS_BASE_URL must end in /v1 or use an /v1 prefix supported by your endpoint.'


OCE_REPO="${OCE_REPO:-$SCRIPT_DIR/../openclaw-enterprise}"
OCC_BIN="$OCE_REPO/deploy/rhoai/bin/occ"
install -d -m 700 "$OCC_INPUT_DIRECTORY/agents"
[[ -d "$OCE_REPO/.git" ]] || fail "OCE repository not found: $OCE_REPO"
if [[ ! -x "$OCC_BIN" ]]; then
  log 'Building the occ CLI...'
  # shellcheck disable=SC2030
  (cd "$OCE_REPO"; export OCE_CHECKOUT="$OCE_REPO"; deploy/rhoai/scripts/build-occ)
fi

write_state() {
  cat > "$STATE_FILE" <<STATE
AGENT_NAME="$AGENT_NAME"
OCC_NAMESPACE="$OCC_NAMESPACE"
MODEL_NAME="$MODEL_NAME"
ENMAAS_BASE_URL="$ENMAAS_BASE_URL"
ENMAAS_HOST="$ENMAAS_HOST"
CONNECTION_TEMPLATE_ID="${CONNECTION_TEMPLATE_ID:-}"
SOURCE_ID="${SOURCE_ID:-}"
CONFIGURATION_ID="${CONFIGURATION_ID:-}"
AGENT_ID="${AGENT_ID:-}"
AGENT_PRINCIPAL="${AGENT_PRINCIPAL:-}"
AGENT_SA="${AGENT_SA:-}"
GATEWAY_SA="${GATEWAY_SA:-}"
ROLE_ID="${ROLE_ID:-}"
ACCESS_BINDING_ID="${ACCESS_BINDING_ID:-}"
DEPLOYMENT_ID="${DEPLOYMENT_ID:-}"
BROWSER_HOST="${BROWSER_HOST:-}"
BROWSER_ORIGIN="${BROWSER_ORIGIN:-}"
ENDPOINT_NAME="${ENDPOINT_NAME:-}"
STATE
  chmod 600 "$STATE_FILE"
}

occ_cli() {
  "$OCC_BIN" --namespace "$OCC_NAMESPACE" --url "$OCC_URL" \
    --service-key-file "$OCC_SERVICE_KEY_FILE" "$@"
}
occ_api_post() {
  local key; key="$(jq -er '.data.key' "$OCC_SERVICE_KEY_FILE")"
  curl --fail-with-body --silent --show-error --request POST \
    --header "x-api-key: $key" --header 'Content-Type: application/json' \
    --data-binary "@$2" "$OCC_URL$1"
  unset key
}

log 'Checking OpenShift and OCE...'
oc whoami >/dev/null || fail 'You are not logged in to OpenShift.'
CURRENT_CONTEXT="$(oc config current-context)"
[[ "$CURRENT_CONTEXT" == *"$CLUSTER_NAME"* ]] || fail "Wrong OpenShift context: $CURRENT_CONTEXT"
oc -n openclaw-system get deployment/openclaw-enterprise-api >/dev/null
occ_cli installation get >/dev/null
oc -n openclaw-system get gateway oce-agent-gateways >/dev/null ||
  fail 'Private Agent routing is required. Run create-agent.sh once before creating the EnMaaS Agent.'
TENANT_NAMESPACE="$(oc get namespaces -l "openclaw.dev/namespace=$OCC_NAMESPACE" -o json |
  jq -er '.items | if length == 1 then .[0].metadata.name else error("expected one tenant namespace") end')"
GATEWAY_NAMESPACE="$TENANT_NAMESPACE"

log 'Approving the EnMaaS endpoint...'
if [[ -z "${CONNECTION_TEMPLATE_ID:-}" ]]; then
  jq -n --arg namespace "$OCC_NAMESPACE" --arg host "$ENMAAS_HOST" \
    --arg path "$ENMAAS_RESPONSE_PATH" '{
      displayName:"EnMaaS model endpoint", mode:"static", namespaceId:$namespace,
      destinations:[{host:$host, method:"POST", path:$path, port:443}]
    }' > "$OCC_INPUT_DIRECTORY/enmaas-template.json"
  CONNECTION_TEMPLATE_ID="$(
    occ_api_post /connection-templates "$OCC_INPUT_DIRECTORY/enmaas-template.json" | jq -er '.data.id'
  )"
  rm -f "$OCC_INPUT_DIRECTORY/enmaas-template.json"
  write_state
else
  log 'Using the existing EnMaaS connection template.'
fi

log 'Registering the EnMaaS credential source...'
if [[ -z "${SOURCE_ID:-}" ]]; then
  [[ "${ENMAAS_KEY:-}" != replace-with-* ]] || ENMAAS_KEY=''
  if [[ -z "${ENMAAS_KEY:-}" ]]; then
    [[ -t 0 ]] || fail 'ENMAAS_KEY is required. Set it in secrets.env or the environment.'
    read -r -s -p 'EnMaaS API key: ' ENMAAS_KEY
    printf '\n' >&2
  fi
  [[ -n "$ENMAAS_KEY" ]] || fail 'ENMAAS_KEY cannot be empty.'
  printf '%s' "$ENMAAS_KEY" | jq -Rs --arg name "$AGENT_NAME-model" \
    --arg template "$CONNECTION_TEMPLATE_ID" '{
      name:$name, type:"static", connectionTemplateId:$template, secret:gsub("\\n"; "")
    }' > "$OCC_INPUT_DIRECTORY/enmaas-source.json"
  unset ENMAAS_KEY
  SOURCE_ID="$(occ_cli credential-source create --file "$OCC_INPUT_DIRECTORY/enmaas-source.json" -o json | jq -r .id)"
  rm -f "$OCC_INPUT_DIRECTORY/enmaas-source.json"
  [[ -n "$SOURCE_ID" && "$SOURCE_ID" != null ]] || fail 'Failed to create the EnMaaS credential source.'
  write_state
else
  log 'Using the existing EnMaaS credential source.'
fi

log 'Creating the Agent Configuration...'
if [[ -z "${CONFIGURATION_ID:-}" ]]; then
  jq --arg name "$AGENT_NAME" --arg model "$MODEL_NAME" '
    .values.agents.entries.main.name=$name |
    .values.agents.entries.main.identity.name=$name |
    .values.agents.defaults.model="codex/"+$model |
    .values.agents.defaults.models={("codex/"+$model):{agentRuntime:{id:"codex"}}} |
    .values.models.providers.codex.models=[{id:$model,name:$model}]
  ' "$OCE_REPO/deploy/rhoai/manifests/openshift/codex-luna-configuration.json" \
    > "$OCC_INPUT_DIRECTORY/enmaas-configuration.json"
  CONFIGURATION_ID="$(occ_cli configuration create --file "$OCC_INPUT_DIRECTORY/enmaas-configuration.json" -o json | jq -r .id)"
  rm -f "$OCC_INPUT_DIRECTORY/enmaas-configuration.json"
  [[ -n "$CONFIGURATION_ID" && "$CONFIGURATION_ID" != null ]] || fail 'Failed to create the Configuration.'
  write_state
else
  log 'Using the existing EnMaaS Agent Configuration.'
fi

log 'Creating the Agent...'
if [[ -z "${AGENT_ID:-}" ]]; then
  jq -n --arg name "$AGENT_NAME" --arg configuration "$CONFIGURATION_ID" \
    --arg source "$SOURCE_ID" '{
      name:$name, configurationId:$configuration, executionMode:"dedicated",
      harnessAuth:{method:"credential_source", sourceId:$source},
      credentialSources:[{sourceId:$source}]
    }' > "$OCC_INPUT_DIRECTORY/enmaas-agent.json"
  occ_cli agent create --file "$OCC_INPUT_DIRECTORY/enmaas-agent.json" -o json \
    > "$OCC_INPUT_DIRECTORY/enmaas-agent-response.json"
  rm -f "$OCC_INPUT_DIRECTORY/enmaas-agent.json"
  AGENT_ID="$(jq -r .id "$OCC_INPUT_DIRECTORY/enmaas-agent-response.json")"
  AGENT_PRINCIPAL="$(jq -r .servicePrincipalId "$OCC_INPUT_DIRECTORY/enmaas-agent-response.json")"
  AGENT_SA="agent-$(printf '%s' "$AGENT_ID" | shasum -a 256 | awk '{print substr($1,1,12)}')"
  GATEWAY_SA="gateway-${AGENT_SA#agent-}"
  [[ -n "$AGENT_ID" && "$AGENT_ID" != null ]] || fail 'Failed to create the Agent.'
  write_state
else
  AGENT_SA="agent-$(printf '%s' "$AGENT_ID" | shasum -a 256 | awk '{print substr($1,1,12)}')"
  GATEWAY_SA="gateway-${AGENT_SA#agent-}"
  log 'Using the existing EnMaaS Agent.'
fi

log 'Configuring browser chat...'
INSTALLATION_ID="$(occ_cli installation get -o json | jq -er .id)"
DOMAIN="$(yq -r '.agentNativeAdmin.domain' "$OCC_INPUT_DIRECTORY/values.yaml")"
DIGEST="$(printf '%s\0%s\0%s' "$INSTALLATION_ID" "$OCC_NAMESPACE" "$AGENT_ID" |
  shasum -a 256 | awk '{print $1}' | cut -c1-32)"
BROWSER_HOST="agent-$DIGEST.$DOMAIN"
BROWSER_ORIGIN="https://$BROWSER_HOST"
ENDPOINT_NAME="occ-admin-${AGENT_SA#agent-}"
occ_cli configuration get "$CONFIGURATION_ID" -o json > "$OCC_INPUT_DIRECTORY/enmaas-browser-current.json"
CHANGED_MARKER="$OCC_INPUT_DIRECTORY/enmaas-browser-changed"
python3 - "$OCC_INPUT_DIRECTORY/enmaas-browser-current.json" \
  "$OCC_INPUT_DIRECTORY/enmaas-browser-update.json" "$CHANGED_MARKER" "$BROWSER_ORIGIN" <<'PY'
import json, sys
from pathlib import Path
source, target, marker, origin = sys.argv[1:]
doc=json.loads(Path(source).read_text()); values=doc['values']
gateway=values['gateway']; auth=gateway.setdefault('auth',{}); ui=gateway.setdefault('controlUi',{})
gateway['publicOrigin']=origin
auth.update(mode='trusted-proxy', trustedProxy={
  'userHeader':'x-occ-identity','allowUsers':['occ-workspace-files'],
  'requiredHeaders':['x-openclaw-scopes']})
auth['identityScopes']={'occ-workspace-files':['operator.admin']}
ui['enabled']=True
origins=[v for v in ui.get('allowedOrigins',[]) if isinstance(v,str)]
for candidate in ['http://127.0.0.1:18789','http://localhost:18789',origin]:
    if candidate not in origins: origins.append(candidate)
changed=(gateway.get('publicOrigin') != origin or auth.get('mode') != 'trusted-proxy' or
  auth.get('trustedProxy') != auth['trustedProxy'] or auth.get('identityScopes') != auth['identityScopes'] or
  ui.get('enabled') is not True or origin not in ui.get('allowedOrigins',[]))
ui['allowedOrigins']=origins
Path(target).write_text(json.dumps({'values':values,'expectedGeneration':doc.get('generation')},indent=2)+'\n')
Path(marker).write_text('1' if changed else '0')
PY
if [[ "$(cat "$CHANGED_MARKER")" == "1" ]]; then
  occ_cli configuration update "$CONFIGURATION_ID" \
    --file "$OCC_INPUT_DIRECTORY/enmaas-browser-update.json" -o json \
    > "$OCC_INPUT_DIRECTORY/enmaas-browser-response.json"
else
  log 'Browser settings are already present in the EnMaaS Configuration.'
fi
rm -f "$OCC_INPUT_DIRECTORY/enmaas-browser-current.json" \
      "$OCC_INPUT_DIRECTORY/enmaas-browser-update.json" "$CHANGED_MARKER"
write_state

log 'Creating the credential-source IAM role...'
if [[ -z "${ROLE_ID:-}" ]]; then
  jq -n '{name:"Use an EnMaaS credential source",permissions:[{action:"operate",resourceKind:"credential_source"}]}' \
    > "$OCC_INPUT_DIRECTORY/enmaas-role.json"
  ROLE_ID="$(occ_cli iam role create --file "$OCC_INPUT_DIRECTORY/enmaas-role.json" -o json | jq -r .id)"
  rm -f "$OCC_INPUT_DIRECTORY/enmaas-role.json"
  [[ -n "$ROLE_ID" && "$ROLE_ID" != null ]] || fail 'Failed to create the IAM role.'
  write_state
else
  log 'Using the existing EnMaaS IAM role.'
fi

log 'Binding the Agent to its EnMaaS credential source...'
jq -n --arg principal "$AGENT_PRINCIPAL" --arg role "$ROLE_ID" --arg source "$SOURCE_ID" '{
  subjectKind:"identity",subjectId:$principal,roleId:$role,
  resourceKind:"credential_source",resourceId:$source
}' > "$OCC_INPUT_DIRECTORY/enmaas-binding.json"
if [[ -z "${ACCESS_BINDING_ID:-}" ]]; then
  ACCESS_BINDING_ID="$(occ_cli iam access-binding create --file "$OCC_INPUT_DIRECTORY/enmaas-binding.json" -o json | jq -r .id)"
  [[ -n "$ACCESS_BINDING_ID" && "$ACCESS_BINDING_ID" != null ]] || fail 'Failed to create the access binding.'
  write_state
else
  log 'Using the existing EnMaaS access binding.'
fi
rm -f "$OCC_INPUT_DIRECTORY/enmaas-binding.json"

log 'Admitting the Agent Gateway...'
oc -n "$GATEWAY_NAMESPACE" create role oce-fixed-uid-1000-agent-gateway \
  --verb=use --resource=securitycontextconstraints.security.openshift.io \
  --resource-name=oce-fixed-uid-1000 --dry-run=client -o yaml | oc apply -f -
oc -n "$GATEWAY_NAMESPACE" create rolebinding "oce-fixed-uid-1000-$GATEWAY_SA" \
  --role=oce-fixed-uid-1000-agent-gateway \
  --serviceaccount="$GATEWAY_NAMESPACE:$GATEWAY_SA" \
  --dry-run=client -o yaml | oc apply -f -
oc auth can-i use scc/oce-fixed-uid-1000 -n "$GATEWAY_NAMESPACE" \
  --as="system:serviceaccount:$GATEWAY_NAMESPACE:$GATEWAY_SA" | grep -qx yes ||
  fail 'The EnMaaS Agent Gateway cannot use oce-fixed-uid-1000.'
oc -n openclaw-system create rolebinding "oce-runtime-pull-${AGENT_SA#agent-}" \
  --clusterrole=system:image-puller \
  --serviceaccount="$GATEWAY_NAMESPACE:$GATEWAY_SA" \
  --dry-run=client -o yaml | oc apply -f -

cat > "$OCC_INPUT_DIRECTORY/enmaas-harness-overrides.json" <<JSON
{"modelProvider":{"protocol":"openai-responses","baseUrl":"$ENMAAS_BASE_URL","supportsStandaloneWebSearch":false}}
JSON

if [[ -n "${DEPLOYMENT_ID:-}" && "$REDEPLOY" -ne 1 ]]; then
  EXISTING_STATUS="$(occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID" -o json | jq -r .status)"
  [[ "$EXISTING_STATUS" != "failed" ]] || REDEPLOY=1
fi
if [[ -z "${DEPLOYMENT_ID:-}" || "$REDEPLOY" -eq 1 ]]; then
  AGENT_STATE="$(occ_cli agent get "$AGENT_ID" -o json)"
  ACTIVE_REVISION_ID="$(jq -r '.activeRevisionId // empty' <<<"$AGENT_STATE")"
  if [[ -n "$ACTIVE_REVISION_ID" ]]; then
    log 'Stopping the active EnMaaS revision...'
    occ_cli agent stop "$AGENT_ID"
    for _ in $(seq 1 120); do
      AGENT_STATE="$(occ_cli agent get "$AGENT_ID" -o json)"
      ACTIVE_REVISION_ID="$(jq -r '.activeRevisionId // empty' <<<"$AGENT_STATE")"
      DESIRED_STATE="$(jq -r '.desiredRuntimeState // empty' <<<"$AGENT_STATE")"
      [[ -z "$ACTIVE_REVISION_ID" && "$DESIRED_STATE" == "stopped" ]] && break
      sleep 5
    done
    [[ -z "$ACTIVE_REVISION_ID" ]] || fail 'Timed out stopping the EnMaaS Agent.'
  fi
  log 'Deploying the EnMaaS Agent...'
  DEPLOYMENT_ID="$(
    occ_cli agent deploy "$AGENT_ID" \
      --harness-overrides "$OCC_INPUT_DIRECTORY/enmaas-harness-overrides.json" \
      -o json | jq -r .id
  )"
  [[ -n "$DEPLOYMENT_ID" && "$DEPLOYMENT_ID" != null ]] || fail 'Failed to deploy the EnMaaS Agent.'
  write_state
else
  log 'Using the existing EnMaaS deployment.'
fi

log 'Waiting for this Agent workspace Namespace...'
WORKSPACE_NAMESPACE=''
for _ in $(seq 1 300); do
  WORKSPACE_NAMESPACE="$(oc get pods -A -l "openclaw.dev/agent=$AGENT_ID" -o json |
    jq -r '.items | map(select(.metadata.namespace | startswith("openshell-"))) |
           if length > 0 then .[0].metadata.namespace else "" end')"
  [[ -n "$WORKSPACE_NAMESPACE" ]] && break
  sleep 3
done
[[ -n "$WORKSPACE_NAMESPACE" ]] || fail 'Timed out waiting for the EnMaaS workspace.'

log "Granting image pull in workspace Namespace '$WORKSPACE_NAMESPACE'..."
oc -n openclaw-system create rolebinding "oce-runtime-pull-sandbox-${AGENT_SA#agent-}" \
  --clusterrole=system:image-puller \
  --serviceaccount="$WORKSPACE_NAMESPACE:openshell-sandbox" \
  --dry-run=client -o yaml | oc apply -f -

log 'Waiting for the EnMaaS deployment to succeed...'
STATUS=''
for _ in $(seq 1 120); do
  STATUS="$(occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID" -o json | jq -r .status)"
  [[ "$STATUS" == "succeeded" ]] && break
  if [[ "$STATUS" == "failed" ]]; then
    occ_cli agent deployment-status "$AGENT_ID" "$DEPLOYMENT_ID"
    fail 'EnMaaS Agent deployment failed.'
  fi
  sleep 5
done
[[ "$STATUS" == "succeeded" ]] || fail 'Timed out waiting for the EnMaaS deployment.'

log 'Publishing the EnMaaS browser endpoint...'
if [[ "$(yq -r '.agentNativeAdmin.enabled' "$OCC_INPUT_DIRECTORY/values.yaml")" != "true" ]]; then
  yq -i '.agentNativeAdmin.enabled = true' "$OCC_INPUT_DIRECTORY/values.yaml"
  # shellcheck disable=SC2031
  (cd "$OCE_REPO"; export OCE_CHECKOUT="$OCE_REPO"
    helm upgrade --install oce deploy/helm/openclaw-enterprise \
      --namespace openclaw-system -f "$OCC_INPUT_DIRECTORY/values.yaml" \
      --take-ownership --wait --timeout 7m)
fi
export TLS_NAMESPACE=openclaw-system ENDPOINT_HOST="$BROWSER_HOST" \
  ENDPOINT_NAME="$ENDPOINT_NAME" ENDPOINT_SERVICE=openclaw-enterprise-api ENDPOINT_PORT=8080
(cd "$OCE_REPO"
  envsubst < deploy/rhoai/manifests/native-admin/issuer.yaml | oc apply -f -
  envsubst < deploy/rhoai/manifests/native-admin/solver-network-policy.yaml | oc apply -f -
  for manifest in ingress certificate; do
    envsubst < "deploy/rhoai/manifests/native-admin/$manifest.yaml" | oc apply -f -
  done)
oc -n "$TLS_NAMESPACE" wait --for=condition=Ready certificate/"$ENDPOINT_NAME" --timeout=5m
write_state

log 'Verifying EnMaaS native browser access...'
COOKIE_FILE="$(mktemp)"; SIGNIN_BODY="$(mktemp)"; STATUS_FILE="$(mktemp)"
trap 'rm -f "$COOKIE_FILE" "$SIGNIN_BODY" "$STATUS_FILE"' EXIT
jq -n --arg email "$OCC_ADMIN_EMAIL" \
  --arg password "$(cat "$OCC_INPUT_DIRECTORY/initial-admin-password")" \
  '{email:$email,password:$password}' > "$SIGNIN_BODY"
curl --fail-with-body --silent --show-error --cookie-jar "$COOKIE_FILE" \
  --header 'Content-Type: application/json' --data-binary @"$SIGNIN_BODY" \
  "$OCC_URL/api/auth/sign-in/email" >/dev/null
curl --fail-with-body --silent --show-error --cookie "$COOKIE_FILE" \
  --header "Origin: $OCC_URL" \
  "$OCC_URL/namespaces/$OCC_NAMESPACE/agents/$AGENT_ID/native-admin" > "$STATUS_FILE"
NATIVE_STATUS="$(jq -er '.data.status' "$STATUS_FILE")"
[[ "$NATIVE_STATUS" == "available" ]] || fail "EnMaaS native status is '$NATIVE_STATUS', expected 'available'."

log 'EnMaaS Agent created and deployed successfully.'
printf '  Agent:       %s\n' "$AGENT_NAME"
printf '  Agent ID:    %s\n' "$AGENT_ID"
printf '  Revision:    %s\n' "$DEPLOYMENT_ID"
printf '  Model:       %s\n' "$MODEL_NAME"
printf '  Provider:    %s\n' "$ENMAAS_BASE_URL"
printf '  Browser URL: %s\n' "$BROWSER_ORIGIN/"
printf '  State file:  %s\n' "$STATE_FILE"
if [[ "$CHAT" -eq 1 ]]; then
  log 'Sending one EnMaaS CLI chat turn...'
  "$SCRIPT_DIR/chat-test.sh" --agent "$AGENT_NAME" 'Reply with exactly: ENMAAS_OK'
fi
