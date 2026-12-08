#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Enable the OCE-native browser chat endpoint for the saved Agent.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_NAME="${AGENT_NAME:-codex}"
DRY_RUN=0
REDEPLOY=0
CHAT=0
SKIP_VERIFY=0

usage() {
  cat <<'USAGE'
Usage: enable-browser-chat.sh [options]

Options:
  --agent-name NAME  Agent state to use (default: codex)
  --dry-run          Show the target and planned changes; change nothing.
  --redeploy       Deploy a new Agent revision even if the Configuration
                   already has the required browser settings.
  --chat           Run chat-test.sh after enabling and verification.
  --skip-verify    Skip browser-session status verification. Use this only if
                   password sign-in is unavailable.
  -h, --help     Show this help.

The script uses oce.env and the selected Agent state file. It enables
agentNativeAdmin in Helm values, publishes the derived Agent hostname through
OpenShift, updates the saved Agent Configuration with trusted-proxy browser
settings, redeploys when needed, and verifies native access is "available".
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent-name) AGENT_NAME="${2:?--agent-name requires a value}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --redeploy) REDEPLOY=1; shift ;;
    --chat) CHAT=1; shift ;;
    --skip-verify) SKIP_VERIFY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log() { printf '\n==> %s\n' "$*" >&2; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

for command in oc helm jq yq envsubst python3 curl shasum; do
  command -v "$command" >/dev/null 2>&1 ||
    fail "Required command not found: $command"
done

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-oce-env.sh"
load_oce_environment
[[ -n "${OCC_NAMESPACE:-}" ]] || fail 'oce.env not found or incomplete. Run create-oce.sh first.'

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-agent-state.sh"
STATE_FILE="$(agent_state_file "$AGENT_NAME")"
[[ -f "$STATE_FILE" ]] ||
  fail "Agent state not found for '$AGENT_NAME'. Run create-agent.sh --agent-name '$AGENT_NAME' first."
# shellcheck disable=SC1090
source "$STATE_FILE"

OCE_REPO="${OCE_REPO:-$SCRIPT_DIR/../openclaw-enterprise}"
OCC_BIN="$OCE_REPO/deploy/rhoai/bin/occ"
[[ -d "$OCE_REPO/.git" ]] || fail "OCE repository not found: $OCE_REPO"
[[ -x "$OCC_BIN" ]] || fail "occ CLI not found: $OCC_BIN"

occ_cli() {
  "$OCC_BIN" \
    --namespace "$OCC_NAMESPACE" \
    --url "$OCC_URL" \
    --service-key-file "$OCC_SERVICE_KEY_FILE" \
    "$@"
}

log 'Checking OpenShift target...'
oc whoami >/dev/null || fail 'You are not logged in to OpenShift.'
CURRENT_CONTEXT="$(oc config current-context)"
[[ "$CURRENT_CONTEXT" == *"$CLUSTER_NAME"* ]] ||
  fail "Selected context '$CURRENT_CONTEXT' does not contain '$CLUSTER_NAME'."

log 'Reading Installation and deriving the Agent browser hostname...'
INSTALLATION_JSON="$(occ_cli installation get -o json)"
INSTALLATION_ID="$(jq -er '.id' <<<"$INSTALLATION_JSON")"
DOMAIN="$(yq -r '.agentNativeAdmin.domain' "$OCC_INPUT_DIRECTORY/values.yaml")"
[[ -n "$DOMAIN" && "$DOMAIN" != null ]] ||
  fail 'agentNativeAdmin.domain is missing from values.yaml.'

DIGEST="$(
  printf '%s\0%s\0%s' "$INSTALLATION_ID" "$OCC_NAMESPACE" "$AGENT_ID" |
  shasum -a 256 |
  awk '{print $1}' |
  cut -c1-32
)"
BROWSER_HOST="agent-$DIGEST.$DOMAIN"
BROWSER_ORIGIN="https://$BROWSER_HOST"
ENDPOINT_NAME="occ-admin-${AGENT_SA#agent-}"
LAUNCHER_ENABLED="$(yq -r '.agentNativeAdmin.enabled' "$OCC_INPUT_DIRECTORY/values.yaml")"

printf '  Agent:          %s\n' "$AGENT_NAME"
printf '  Agent ID:       %s\n' "$AGENT_ID"
printf '  Browser host:   %s\n' "$BROWSER_HOST"
printf '  Browser origin: %s\n' "$BROWSER_ORIGIN"
printf '  Launcher:       %s\n' "$LAUNCHER_ENABLED"

if [[ "$DRY_RUN" -eq 1 ]]; then
  log 'Dry run: planned changes...'
  cat <<PLAN
  Helm:
    agentNativeAdmin.enabled=true
    upgrade openclaw-system/oce when needed

  OpenShift:
    Issuer occ-public-http01
    NetworkPolicy occ-public-http01-router-ingress
    Ingress $ENDPOINT_NAME
    Certificate $ENDPOINT_NAME

  Agent Configuration:
    gateway.publicOrigin=$BROWSER_ORIGIN
    gateway.auth.mode=trusted-proxy
    trusted proxy headers and occ-workspace-files operator.admin scope
    controlUi.enabled=true
    exact browser origin added to controlUi.allowedOrigins

  Agent:
    redeploy only when Configuration changes or --redeploy is supplied
PLAN
  log 'Dry run complete. No changes were made.'
  exit 0
fi

if [[ "$LAUNCHER_ENABLED" != "true" ]]; then
  log 'Enabling the native browser launcher...'
  yq -i '.agentNativeAdmin.enabled = true' "$OCC_INPUT_DIRECTORY/values.yaml"
  (
    cd "$OCE_REPO"
    export OCE_CHECKOUT="$OCE_REPO"
    helm upgrade --install oce deploy/helm/openclaw-enterprise \
      --namespace openclaw-system \
      -f "$OCC_INPUT_DIRECTORY/values.yaml" \
      --take-ownership \
      --wait \
      --timeout 7m
  )
else
  log 'Native browser launcher is already enabled.'
fi

log 'Publishing the Agent browser endpoint...'
export TLS_NAMESPACE=openclaw-system
export ENDPOINT_HOST="$BROWSER_HOST"
export ENDPOINT_NAME
export ENDPOINT_SERVICE=openclaw-enterprise-api
export ENDPOINT_PORT=8080

(
  cd "$OCE_REPO"
  envsubst < deploy/rhoai/manifests/native-admin/issuer.yaml | oc apply -f -
  envsubst < deploy/rhoai/manifests/native-admin/solver-network-policy.yaml | oc apply -f -
  for manifest in ingress certificate; do
    envsubst < "deploy/rhoai/manifests/native-admin/$manifest.yaml" | oc apply -f -
  done
)

oc -n "$TLS_NAMESPACE" wait --for=condition=Ready \
  certificate/"$ENDPOINT_NAME" --timeout=5m

log 'Merging browser settings into the Agent Configuration...'
CURRENT_CONFIG="$OCC_INPUT_DIRECTORY/browser-configuration-current.json"
UPDATE_CONFIG="$OCC_INPUT_DIRECTORY/browser-configuration-update.json"
CHANGED_MARKER="$OCC_INPUT_DIRECTORY/browser-configuration-changed"

occ_cli configuration get "$CONFIGURATION_ID" -o json > "$CURRENT_CONFIG"

python3 - "$CURRENT_CONFIG" "$UPDATE_CONFIG" "$CHANGED_MARKER" "$BROWSER_ORIGIN" <<'PY'
import json
import sys
from pathlib import Path

current_path, update_path, marker_path, origin = sys.argv[1:]
doc = json.loads(Path(current_path).read_text())
values = doc["values"]
gateway = values["gateway"]
auth = gateway.setdefault("auth", {})
control_ui = gateway.setdefault("controlUi", {})

gateway["publicOrigin"] = origin
auth["mode"] = "trusted-proxy"
auth["trustedProxy"] = {
    "userHeader": "x-occ-identity",
    "allowUsers": ["occ-workspace-files"],
    "requiredHeaders": ["x-openclaw-scopes"],
}
auth["identityScopes"] = {"occ-workspace-files": ["operator.admin"]}
control_ui["enabled"] = True
origins = [value for value in control_ui.get("allowedOrigins", []) if isinstance(value, str)]
if origin not in origins:
    origins.append(origin)
control_ui["allowedOrigins"] = origins

desired = {
    "publicOrigin": gateway.get("publicOrigin"),
    "authMode": auth.get("mode"),
    "trustedProxy": auth.get("trustedProxy"),
    "identityScopes": auth.get("identityScopes"),
    "controlUiEnabled": control_ui.get("enabled"),
    "allowedOrigins": control_ui.get("allowedOrigins"),
}
changed = any([
    gateway.get("publicOrigin") != origin,
    auth.get("mode") != "trusted-proxy",
    auth.get("trustedProxy") != desired["trustedProxy"],
    auth.get("identityScopes") != desired["identityScopes"],
    control_ui.get("enabled") is not True,
    origin not in [value for value in control_ui.get("allowedOrigins", []) if isinstance(value, str)],
])
Path(update_path).write_text(json.dumps({
    "values": values,
    "expectedGeneration": doc.get("generation"),
}, indent=2) + "\n")
Path(marker_path).write_text("1" if changed else "0")
PY

CONFIG_CHANGED="$(cat "$CHANGED_MARKER")"
if [[ "$CONFIG_CHANGED" == "1" ]]; then
  occ_cli configuration update "$CONFIGURATION_ID" \
    --file "$UPDATE_CONFIG" \
    -o json > "$OCC_INPUT_DIRECTORY/browser-configuration-response.json"
  jq -r '"Configuration updated to generation \(.generation)"' \
    "$OCC_INPUT_DIRECTORY/browser-configuration-response.json"
else
  log 'Agent Configuration already contains the required browser settings.'
fi

if [[ "$CONFIG_CHANGED" == "1" || "$REDEPLOY" -eq 1 ]]; then
  log 'Deploying a new Agent revision with browser chat settings...'
  "$SCRIPT_DIR/create-agent.sh" \
    --agent-name "$AGENT_NAME" \
    --redeploy
else
  log 'Agent deployment already uses the saved Configuration; skipping redeploy.'
fi

cat > "$OCC_INPUT_DIRECTORY/browser-chat-$AGENT_NAME.env" <<STATE
BROWSER_CHAT_ENABLED="1"
INSTALLATION_ID="$INSTALLATION_ID"
BROWSER_HOST="$BROWSER_HOST"
BROWSER_ORIGIN="$BROWSER_ORIGIN"
ENDPOINT_NAME="$ENDPOINT_NAME"
STATE
chmod 600 "$OCC_INPUT_DIRECTORY/browser-chat-$AGENT_NAME.env"

if [[ "$SKIP_VERIFY" -ne 1 ]]; then
  log 'Verifying native browser status with the bootstrap administrator session...'
  [[ -f "$OCC_INPUT_DIRECTORY/initial-admin-password" ]] ||
    fail 'initial-admin-password not found. Use --skip-verify or sign in through the browser.'

  COOKIE_FILE="$(mktemp)"
  SIGNIN_BODY="$(mktemp)"
  STATUS_FILE="$(mktemp)"
  trap 'rm -f "$COOKIE_FILE" "$SIGNIN_BODY" "$STATUS_FILE"' EXIT

  jq -n \
    --arg email "$OCC_ADMIN_EMAIL" \
    --arg password "$(cat "$OCC_INPUT_DIRECTORY/initial-admin-password")" \
    '{email:$email,password:$password}' > "$SIGNIN_BODY"

  curl --fail-with-body --silent --show-error \
    --cookie-jar "$COOKIE_FILE" \
    --header 'Content-Type: application/json' \
    --data-binary @"$SIGNIN_BODY" \
    "$OCC_URL/api/auth/sign-in/email" >/dev/null

  curl --fail-with-body --silent --show-error \
    --cookie "$COOKIE_FILE" \
    --header "Origin: $OCC_URL" \
    "$OCC_URL/namespaces/$OCC_NAMESPACE/agents/$AGENT_ID/native-admin" \
    > "$STATUS_FILE"

  STATUS="$(jq -er '.data.status' "$STATUS_FILE")"
  STATUS_HOST="$(jq -er '.data.host' "$STATUS_FILE")"
  [[ "$STATUS" == "available" ]] ||
    fail "Native browser status is '$STATUS', expected 'available'."
  [[ "$STATUS_HOST" == "$BROWSER_HOST" ]] ||
    fail "Native browser host mismatch: $STATUS_HOST"

  log 'Native browser chat is available.'
  printf '  URL: %s\n' "$BROWSER_ORIGIN/"
fi

if [[ "$CHAT" -eq 1 ]]; then
  log 'Running a CLI chat test...'
  "$SCRIPT_DIR/chat-test.sh" 'Reply with exactly: OK'
fi

log 'Browser chat setup complete.'
printf '  Console Agent page: %s/console/agents/%s?namespace=%s\n' \
  "$OCC_URL" "$AGENT_ID" "$OCC_NAMESPACE"
printf '  Browser chat URL:   %s/\n' "$BROWSER_ORIGIN"
