#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Create a dedicated ROSA Hosted Control Plane cluster for OCE testing.
# This script follows a standard ROSA Hosted Control Plane installation workflow.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

if [[ -f "$SCRIPT_DIR/config.env" ]]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/config.env"
fi

CLUSTER_NAME="${CLUSTER_NAME:-}"
OCP_VERSION="${OCP_VERSION:-4.22.5}"
MACHINE_POOL_TYPE="${MACHINE_POOL_TYPE:-m5.2xlarge}"
NUM_WORKER_NODES="${NUM_WORKER_NODES:-2}"
AWS_REGION="${AWS_REGION:-us-east-2}"
RH_AWS_REGION="${RH_AWS_REGION:-$AWS_REGION}"
MACHINE_CIDR="${MACHINE_CIDR:-10.0.0.0/16}"

INSTALLER_ROLE="${INSTALLER_ROLE:-}"
SUPPORT_ROLE="${SUPPORT_ROLE:-}"
WORKER_ROLE="${WORKER_ROLE:-}"
OIDC_CONFIG_ID="${OIDC_CONFIG_ID:-}"
PRIVATE_SUBNET="${PRIVATE_SUBNET:-}"
PUBLIC_SUBNET="${PUBLIC_SUBNET:-}"

KERBEROS_PRINCIPAL="${KERBEROS_PRINCIPAL:-}"
AWS_ACCOUNT="${AWS_ACCOUNT:-}"
AWS_ROLE_NAME="${AWS_ROLE_NAME:-}"

OUTPUT_DIR="${OUTPUT_DIR:-$SCRIPT_DIR}"

# rh-aws-saml-login may cache an older AWS_REGION. ROSA subnets and the cluster are
# intentionally pinned to RH_AWS_REGION, so override AWS's selected region.
export AWS_REGION="$RH_AWS_REGION"
export AWS_DEFAULT_REGION="$RH_AWS_REGION"

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  cat <<'USAGE'
Usage: create-rosa-cluster.sh

Create a dedicated ROSA Hosted Control Plane cluster for OCE testing.

Setup:
  cp config.env.example config.env
  chmod 600 config.env
  edit config.env

Configuration is read from config.env. Environment variables can override it.
Required values include CLUSTER_NAME, AWS_ACCOUNT, AWS_ROLE_NAME, the shared
ROSA roles, OIDC_CONFIG_ID, PRIVATE_SUBNET, and PUBLIC_SUBNET.
USAGE
  exit 0
fi

log() {
  printf '\n==> %s\n' "$*" >&2
}

fail() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need_interactive() {
  [[ -t 0 ]] || fail "$*"
}

ensure_brew() {
  if ! command -v brew >/dev/null 2>&1; then
    log 'Homebrew is required. Installing Homebrew...'
    need_interactive 'Homebrew installation requires an interactive terminal.'
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
  command -v brew >/dev/null 2>&1 || fail 'Homebrew installation did not complete.'
}

ensure_formula() {
  local formula="$1"
  if ! command -v "$formula" >/dev/null 2>&1; then
    log "Installing missing tool: ${formula}"
    brew install "$formula"
  fi
}

ensure_command_or_formula() {
  local command="$1"
  local formula="$2"
  if ! command -v "$command" >/dev/null 2>&1; then
    log "Installing missing command '${command}' with Homebrew formula '${formula}'"
    brew install "$formula"
  fi
}

ensure_uv_tool() {
  local tool="$1"
  if ! command -v "$tool" >/dev/null 2>&1; then
    log "Installing missing uv tool: ${tool}"
    uv tool install "$tool" -p python3.14
  fi
}

[[ "$(uname -s)" == "Darwin" ]] || fail 'This script currently targets macOS.'

for setting in CLUSTER_NAME AWS_ACCOUNT AWS_ROLE_NAME INSTALLER_ROLE SUPPORT_ROLE \
               WORKER_ROLE OIDC_CONFIG_ID PRIVATE_SUBNET PUBLIC_SUBNET; do
  [[ -n "${!setting:-}" ]] ||
    fail "Missing required $setting. Copy config.env.example to config.env and set it."
done

log 'Checking and installing required tools...'
ensure_brew

ensure_command_or_formula git git
ensure_command_or_formula jq jq
ensure_command_or_formula yq yq
ensure_command_or_formula aws awscli
ensure_command_or_formula rosa rosa-cli
ensure_command_or_formula oc openshift-cli
ensure_command_or_formula kinit krb5
ensure_command_or_formula uv uv
ensure_uv_tool rh-aws-saml-login

log 'Tool versions:'
git --version
jq --version
yq --version
aws --version
rosa version
oc version --client
uv --version
rh-aws-saml-login --help >/dev/null

log 'Checking AWS credentials...'
if ! aws sts get-caller-identity 2>/dev/null | grep -q "\"Account\": \"${AWS_ACCOUNT}\""; then
  log 'AWS credentials are missing or point to the wrong account. Checking Kerberos before SAML login...'
  if ! klist -s >/dev/null 2>&1; then
    need_interactive 'A Kerberos ticket is required. Please run kinit in an interactive terminal.'
    printf 'No Kerberos ticket found. Run: kinit %s\n' "$KERBEROS_PRINCIPAL"
    read -r 'Press Enter after you have run kinit, or Ctrl-C to stop: '
    klist -s >/dev/null 2>&1 || fail 'Kerberos ticket is still missing.'
  fi
  log 'Starting AWS SAML login...'
  need_interactive 'AWS SAML login requires an interactive terminal.'
  eval "$(rh-aws-saml-login "$AWS_ROLE_NAME" --output env)"
fi

aws sts get-caller-identity | grep -q "\"Account\": \"${AWS_ACCOUNT}\"" ||
  fail "AWS credentials are not for account ${AWS_ACCOUNT}."

log 'Checking ROSA login...'
ROSA_WHOAMI="$(rosa whoami 2>/dev/null || true)"
if ! grep -q "$AWS_ACCOUNT" <<<"$ROSA_WHOAMI"; then
  log 'ROSA is not logged in to the expected account. Starting ROSA login...'
  need_interactive 'ROSA login requires an interactive browser session.'
  rosa login --use-auth-code
  ROSA_WHOAMI="$(rosa whoami 2>/dev/null || true)"
fi

grep -q "$AWS_ACCOUNT" <<<"$ROSA_WHOAMI" ||
  fail 'ROSA is not logged in to the expected OCM organization.'

log 'Validating AWS subnets...'
aws ec2 describe-subnets \
  --subnet-ids "$PRIVATE_SUBNET" "$PUBLIC_SUBNET" >/dev/null

log 'Cluster target:'
printf '  Name:          %s\n' "$CLUSTER_NAME"
printf '  OpenShift:     %s\n' "$OCP_VERSION"
printf '  Workers:       %s x %s\n' "$NUM_WORKER_NODES" "$MACHINE_POOL_TYPE"
printf '  Region:        %s\n' "$AWS_REGION"
printf '  Machine CIDR:  %s\n' "$MACHINE_CIDR"

if rosa describe cluster -c "$CLUSTER_NAME" >/dev/null 2>&1; then
  log "Cluster '${CLUSTER_NAME}' already exists. Skipping creation."
else
  log 'Creating ROSA Hosted Control Plane cluster...'
  rosa create cluster \
    --sts \
    --oidc-config-id "$OIDC_CONFIG_ID" \
    --version="$OCP_VERSION" \
    --cluster-name="$CLUSTER_NAME" \
    --create-admin-user \
    --mode=auto \
    --hosted-cp \
    --subnet-ids="$PRIVATE_SUBNET,$PUBLIC_SUBNET" \
    --compute-machine-type "$MACHINE_POOL_TYPE" \
    --role-arn="$INSTALLER_ROLE" \
    --support-role-arn="$SUPPORT_ROLE" \
    --machine-cidr="$MACHINE_CIDR" \
    --region="$AWS_REGION" \
    --worker-iam-role="$WORKER_ROLE" \
    --replicas="$NUM_WORKER_NODES"
fi

log 'Waiting for cluster installation logs...'
rosa logs install -c "$CLUSTER_NAME" --watch

log 'Checking cluster state...'
STATE="$(rosa describe cluster -c "$CLUSTER_NAME" -o json | jq -r '.state')"
printf '  State: %s\n' "$STATE"
[[ "$STATE" == "ready" ]] || fail "Cluster is not ready. Current state: ${STATE}"

log 'Creating the cluster admin user if needed...'
if rosa describe admin -c "$CLUSTER_NAME" >/dev/null 2>&1; then
  log 'Cluster admin already exists; preserving it.'
else
  rosa create admin -c "$CLUSTER_NAME"
fi

API_URL="$(rosa describe cluster -c "$CLUSTER_NAME" -o json | jq -r '.api.url')"
CONSOLE_URL="$(rosa describe cluster -c "$CLUSTER_NAME" -o json | jq -r '.console.url')"

cat > "$OUTPUT_DIR/cluster.env" <<ENV
CLUSTER_NAME="$CLUSTER_NAME"
API_URL="$API_URL"
CONSOLE_URL="$CONSOLE_URL"
AWS_REGION="$AWS_REGION"
ENV

chmod 600 "$OUTPUT_DIR/cluster.env"

log 'Cluster created successfully.'
printf '  Cluster:  %s\n' "$CLUSTER_NAME"
printf '  API:      %s\n' "$API_URL"
printf '  Console:  %s\n' "$CONSOLE_URL"
printf '  Details:  %s\n' "$OUTPUT_DIR/cluster.env"

log 'Next step:'
printf 'Run: oc login %s\n' "$API_URL"
