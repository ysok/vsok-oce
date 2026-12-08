#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Reset OCE and its test dependencies on the selected ROSA cluster.
# This does not delete or recreate the ROSA cluster itself.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

DRY_RUN=0
CONFIRM=0
FORCE=0
DELETE_CERT_MANAGER=0
BACKUP_STATE=1

usage() {
  cat <<'USAGE'
Usage: reset-oce.sh [--dry-run | --yes] [options]

Reset OCE on the selected OpenShift cluster so create-oce.sh can
perform a clean install. This script does not delete the ROSA cluster.

Modes:
  --dry-run             Show what would be cleaned; change nothing.
  --yes                 Required for destructive execution.

Options:
  --force               Skip graceful OCE API Agent deletion. Use this only if
                        the OCE API is unavailable and namespace deletion is
                        being done manually as a recovery action.
  --delete-cert-manager Also remove cert-manager and its CRDs. By default,
                        cert-manager is retained and reused.
  --no-backup           Delete local private OCE state instead of moving it to
                        a timestamped backup. The default is to preserve it.
  -h, --help            Show this help.

Environment:
  CLUSTER_NAME          ROSA cluster name, normally from cluster.env.
  OCE_REPO              openclaw-enterprise checkout path.
  OCC_INPUT_DIRECTORY   Private OCE state directory.
  OCC_URL               OCE API URL, normally from oce.env.
  OCC_NAMESPACE         OCC Namespace ID, normally from oce.env.
  OCC_SERVICE_KEY_FILE  OCC service key file, normally from oce.env.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --yes)
      CONFIRM=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --delete-cert-manager)
      DELETE_CERT_MANAGER=1
      shift
      ;;
    --no-backup)
      BACKUP_STATE=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'Unknown option: %s\n' "$1" >&2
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

if [[ "$DRY_RUN" -eq 1 && "$CONFIRM" -eq 1 ]]; then
  fail 'Use either --dry-run or --yes, not both.'
fi
if [[ "$DRY_RUN" -ne 1 && "$CONFIRM" -ne 1 ]]; then
  usage >&2
  fail 'Pass --dry-run to inspect the reset, or --yes to execute it.'
fi
if [[ "$FORCE" -eq 1 && "$CONFIRM" -ne 1 ]]; then
  fail '--force is valid only together with --yes.'
fi

for command in oc helm jq; do
  command -v "$command" >/dev/null 2>&1 ||
    fail "Required command not found: $command"
done

if [[ -f "$SCRIPT_DIR/config.env" ]]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/config.env"
fi
if [[ -f "$SCRIPT_DIR/cluster.env" ]]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/cluster.env"
fi

CLUSTER_NAME="${CLUSTER_NAME:-}"
OCE_REPO="${OCE_REPO:-$SCRIPT_DIR/../openclaw-enterprise}"

if [[ -f "$SCRIPT_DIR/oce.env" ]]; then
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/oce.env"
fi

OCC_INPUT_DIRECTORY="${OCC_INPUT_DIRECTORY:-$HOME/.local/state/openclaw-enterprise/$CLUSTER_NAME}"
OCC_URL="${OCC_URL:-}"
OCC_NAMESPACE="${OCC_NAMESPACE:-}"
OCC_SERVICE_KEY_FILE="${OCC_SERVICE_KEY_FILE:-$OCC_INPUT_DIRECTORY/initial-admin-service-key.json}"

[[ -n "$CLUSTER_NAME" ]] ||
  fail 'CLUSTER_NAME is required. Copy config.env.example to config.env and set it.'

log 'Checking OpenShift target...'
oc whoami >/dev/null || fail 'You are not logged in to OpenShift.'
CURRENT_CONTEXT="$(oc config current-context)"
[[ "$CURRENT_CONTEXT" == *"$CLUSTER_NAME"* ]] ||
  fail "Refusing to reset: selected context '$CURRENT_CONTEXT' does not contain '$CLUSTER_NAME'."

printf '  Cluster:       %s\n' "$CLUSTER_NAME"
printf '  Context:       %s\n' "$CURRENT_CONTEXT"
printf '  OCE repo:      %s\n' "$OCE_REPO"
printf '  Private state: %s\n' "$OCC_INPUT_DIRECTORY"
printf '  Cert-manager:  %s\n' \
  "$([[ "$DELETE_CERT_MANAGER" -eq 1 ]] && printf 'delete' || printf 'retain and reuse')"

[[ -d "$OCE_REPO/.git" ]] || fail "OCE repository not found: $OCE_REPO"

OCC_BIN="$OCE_REPO/deploy/rhoai/bin/occ"

occ_for_namespace() {
  local namespace="$1"
  shift
  "$OCC_BIN" \
    --namespace "$namespace" \
    --url "$OCC_URL" \
    --service-key-file "$OCC_SERVICE_KEY_FILE" \
    "$@"
}

collect_agents() {
  AGENT_SPECS=()

  local namespace_ids
  local namespace
  local agent_json
  local agent_id

  if ! namespace_ids="$(
    occ_for_namespace "$OCC_NAMESPACE" namespace list -o json |
    jq -r '.[].id'
  )"; then
    fail 'Could not list OCC Namespaces through the OCE API.'
  fi

  for namespace in $namespace_ids; do
    if ! agent_json="$(
      occ_for_namespace "$namespace" agent list -o json
    )"; then
      fail "Could not list Agents in OCC Namespace $namespace."
    fi

    while IFS= read -r agent_id; do
      [[ -n "$agent_id" ]] && AGENT_SPECS+=("$namespace:$agent_id")
    done < <(jq -r '.[].id' <<<"$agent_json")
  done
}

wait_for_agent_deletion() {
  local attempt
  local spec
  local namespace
  local agent_id
  local agent_json
  local pending=()

  for attempt in $(seq 1 120); do
    pending=()

    for spec in "${AGENT_SPECS[@]}"; do
      namespace="${spec%%:*}"
      agent_id="${spec#*:}"

      if ! agent_json="$(
        occ_for_namespace "$namespace" agent list -o json
      )"; then
        fail "Could not list Agents in OCC Namespace $namespace while waiting for deletion."
      fi

      if jq -e --arg id "$agent_id" 'any(.[]; .id == $id)' \
        <<<"$agent_json" >/dev/null; then
        pending+=("$spec")
      fi
    done

    if [[ "${#pending[@]}" -eq 0 ]]; then
      log 'All OCE Agents were deleted.'
      return 0
    fi

    if (( attempt % 6 == 0 )); then
      log "Waiting for ${#pending[@]} Agent deletion(s) to finish..."
    fi
    sleep 5
  done

  log 'Agents still present after the timeout:'
  printf '  %s\n' "${pending[@]}" >&2
  fail 'Timed out waiting for OCE Agent deletion.'
}

show_agent_inventory() {
  local spec
  if [[ "${#AGENT_SPECS[@]}" -eq 0 ]]; then
    printf '  Agents: none\n' >&2
  else
    printf '  Agents (%d):\n' "${#AGENT_SPECS[@]}" >&2
    for spec in "${AGENT_SPECS[@]}"; do
      printf '    %s\n' "$spec" >&2
    done
  fi
}

if [[ "$DRY_RUN" -eq 1 ]]; then
  log 'Dry run: collecting OCE Agent inventory...'
  if [[ "$FORCE" -eq 1 ]]; then
    printf '  Agents: skipped because --force was requested\n'
  else
    [[ -n "$OCC_NAMESPACE" ]] || fail 'OCC_NAMESPACE is required for Agent inventory.'
    [[ -n "$OCC_URL" ]] || fail 'OCC_URL is required for Agent inventory.'
    [[ -f "$OCC_SERVICE_KEY_FILE" ]] || fail "OCC service key file not found: $OCC_SERVICE_KEY_FILE"
    collect_agents
    show_agent_inventory
  fi

  log 'Dry run: the following would be removed or reset...'
  cat >&2 <<'PLAN'
  Helm releases:
    openclaw-system/oce
    openshell-system/openshell-gateway
    envoy-gateway-system/eg

  OCL/OCE namespaces:
    openclaw-system
    openclaw-postgres
    openshell-system
    agent-sandbox-system
    envoy-gateway-system
    every namespace labeled openclaw.dev/namespace
    every namespace labeled openshell.ai/managed-by=openshell
    every oce-installation-secrets-* namespace

  Cluster-scoped OCE/OpenShell/Envoy/Agent Sandbox/Postgres resources:
    relevant CRDs, ClusterRoles, ClusterRoleBindings, RuntimeClass,
    GatewayClass, and the oce-fixed-uid-1000 SCC

  Node labels:
    oce-role on every worker node

  Local state:
    $OCC_INPUT_DIRECTORY
    $SCRIPT_DIR/oce.env

  ROSA cluster:
    retained
PLAN

  if [[ "$DELETE_CERT_MANAGER" -eq 1 ]]; then
    printf '  Cert-manager: deleted, including its CRDs\n'
  fi
  if [[ "$BACKUP_STATE" -eq 1 ]]; then
    printf '  Local state backup: created next to the original directory\n'
  else
    printf '  Local state backup: disabled with --no-backup\n'
  fi

  log 'Dry run complete. No changes were made.'
  exit 0
fi

if [[ "$FORCE" -eq 0 ]]; then
  if ! oc -n openclaw-system get deployment/openclaw-enterprise-api >/dev/null 2>&1; then
    log 'OCE control plane is absent; skipping graceful Agent API deletion.'
  else
    log 'Deleting Agents through the OCE API...'
    [[ -n "$OCC_NAMESPACE" ]] || fail 'OCC_NAMESPACE is required. Source oce.env or set it explicitly.'
    [[ -n "$OCC_URL" ]] || fail 'OCC_URL is required. Source oce.env or set it explicitly.'
    [[ -f "$OCC_SERVICE_KEY_FILE" ]] || fail "OCC service key file not found: $OCC_SERVICE_KEY_FILE"

    if [[ ! -x "$OCC_BIN" ]]; then
      log 'Building the occ CLI...'
      (
        cd "$OCE_REPO"
        export OCE_CHECKOUT="$OCE_REPO"
        deploy/rhoai/scripts/build-occ
      )
    fi

    collect_agents

    if [[ "${#AGENT_SPECS[@]}" -eq 0 ]]; then
      log 'No OCE Agents found.'
    else
      agent_spec=''
      for agent_spec in "${AGENT_SPECS[@]}"; do
        log "Deleting Agent ${agent_spec#*:} in OCC Namespace ${agent_spec%%:*}..."
        occ_for_namespace "${agent_spec%%:*}" agent delete "${agent_spec#*:}"
      done
      wait_for_agent_deletion
    fi
  fi
else
  log 'Skipping graceful OCE API Agent deletion because --force was requested.'
  log 'Namespace deletion may hang if Agent finalizers or workspaces remain.'
fi

uninstall_helm_release() {
  local namespace="$1"
  local release="$2"

  if helm -n "$namespace" status "$release" >/dev/null 2>&1; then
    log "Uninstalling Helm release $namespace/$release..."
    helm -n "$namespace" uninstall "$release" --wait --timeout 5m
  else
    log "Helm release $namespace/$release is absent."
  fi
}

delete_namespace_if_present() {
  local namespace="$1"

  if oc get namespace "$namespace" >/dev/null 2>&1; then
    log "Deleting Namespace $namespace..."
    oc delete namespace "$namespace" --ignore-not-found --wait --timeout=15m
  else
    log "Namespace $namespace is absent."
  fi
}

delete_cluster_resource_if_present() {
  local resource="$1"

  if oc get "$resource" >/dev/null 2>&1; then
    log "Deleting $resource..."
    oc delete "$resource" --wait --ignore-not-found
  else
    log "$resource is absent."
  fi
}

delete_matching_cluster_roles() {
  local name
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    delete_cluster_resource_if_present "clusterrole.rbac.authorization.k8s.io/$name"
  done < <(
    oc get clusterrole -o json |
    jq -r '.items[].metadata.name | select(
      test("^olm\\.og\\.openclaw-postgres\\.") or
      test("^(crunchybridgeclusters|pgadmins|pgupgrades|postgresclusters)\\.postgres-operator\\.crunchydata\\.com-")
    )'
  )
}

log 'Uninstalling OCE Helm releases...'
uninstall_helm_release openclaw-system oce
uninstall_helm_release openshell-system openshell-gateway
uninstall_helm_release envoy-gateway-system eg

delete_postgres_cluster_if_present() {
  local attempt

  if ! oc get crd/postgresclusters.postgres-operator.crunchydata.com >/dev/null 2>&1; then
    log 'PostgreSQL Cluster CRD is absent.'
    return 0
  fi
  if ! oc get namespace openclaw-postgres >/dev/null 2>&1; then
    log 'openclaw-postgres Namespace is absent.'
    return 0
  fi
  if ! oc -n openclaw-postgres get postgrescluster oce-postgres >/dev/null 2>&1; then
    log 'PostgreSQL Cluster oce-postgres is absent.'
    return 0
  fi

  log 'Deleting PostgreSQL Cluster oce-postgres before its Namespace...'
  oc -n openclaw-postgres delete postgrescluster oce-postgres --ignore-not-found

  for attempt in $(seq 1 60); do
    if ! oc -n openclaw-postgres get postgrescluster oce-postgres >/dev/null 2>&1; then
      log 'PostgreSQL Cluster oce-postgres was deleted.'
      return 0
    fi
    sleep 2
  done

  log 'PostgreSQL Cluster finalizer remains; removing the stale finalizer...'
  oc -n openclaw-postgres patch postgrescluster oce-postgres \
    --type=json \
    -p='[{"op":"remove","path":"/metadata/finalizers"}]'

  for attempt in $(seq 1 30); do
    if ! oc -n openclaw-postgres get postgrescluster oce-postgres >/dev/null 2>&1; then
      log 'PostgreSQL Cluster oce-postgres was deleted after finalizer cleanup.'
      return 0
    fi
    sleep 2
  done

  fail 'Timed out deleting PostgreSQL Cluster oce-postgres.'
}

log 'Deleting the PostgreSQL custom resource first...'
delete_postgres_cluster_if_present

log 'Deleting OCL/OCE-managed Namespaces...'
delete_namespace_if_present openclaw-system
delete_namespace_if_present openclaw-postgres
delete_namespace_if_present openshell-system
delete_namespace_if_present agent-sandbox-system
delete_namespace_if_present envoy-gateway-system

while IFS= read -r namespace; do
  [[ -n "$namespace" ]] && delete_namespace_if_present "$namespace"
done < <(
  oc get namespaces -l 'openclaw.dev/namespace' -o json |
  jq -r '.items[].metadata.name'
)

while IFS= read -r namespace; do
  [[ -n "$namespace" ]] && delete_namespace_if_present "$namespace"
done < <(
  oc get namespaces -l 'openshell.ai/managed-by=openshell' -o json |
  jq -r '.items[].metadata.name'
)

while IFS= read -r namespace; do
  [[ -n "$namespace" ]] && delete_namespace_if_present "$namespace"
done < <(
  oc get namespaces -o json |
  jq -r '.items[].metadata.name | select(test("^oce-installation-secrets-"))'
)

log 'Deleting cluster-scoped OCE/OpenShell/Agent Sandbox/Envoy resources...'
delete_cluster_resource_if_present runtimeclass.node.k8s.io/openshell-sandbox
delete_cluster_resource_if_present gatewayclass.gateway.networking.k8s.io/eg
delete_cluster_resource_if_present securitycontextconstraints.security.openshift.io/oce-fixed-uid-1000

delete_cluster_resource_if_present clusterrole.rbac.authorization.k8s.io/agent-sandbox-controller
delete_cluster_resource_if_present clusterrolebinding.rbac.authorization.k8s.io/agent-sandbox-controller
delete_cluster_resource_if_present clusterrole.rbac.authorization.k8s.io/openshell-gateway-node-reader-openshell-system
delete_cluster_resource_if_present clusterrolebinding.rbac.authorization.k8s.io/openshell-gateway-node-reader-openshell-system

for clusterrole in \
  oce-openclaw-gateway-observer \
  oce-openclaw-namespace-observer \
  oce-openclaw-namespace-worker \
  oce-openclaw-tenant-api \
  oce-openclaw-tenant-configuration \
  oce-openclaw-tenant-worker \
  'eg-gateway-helm-certgen:envoy-gateway-system' \
  'eg-gateway-helm-envoy-gateway-role'; do
  delete_cluster_resource_if_present "clusterrole.rbac.authorization.k8s.io/$clusterrole"
done

for clusterrolebinding in \
  oce-openclaw-api-namespaces \
  oce-openclaw-worker-namespaces \
  'eg-gateway-helm-certgen:envoy-gateway-system' \
  'eg-gateway-helm-envoy-gateway-rolebinding'; do
  delete_cluster_resource_if_present "clusterrolebinding.rbac.authorization.k8s.io/$clusterrolebinding"
done

for crd in \
  backends.gateway.envoyproxy.io \
  backendtrafficpolicies.gateway.envoyproxy.io \
  clienttrafficpolicies.gateway.envoyproxy.io \
  envoyextensionpolicies.gateway.envoyproxy.io \
  envoypatchpolicies.gateway.envoyproxy.io \
  envoyproxies.gateway.envoyproxy.io \
  httproutefilters.gateway.envoyproxy.io \
  securitypolicies.gateway.envoyproxy.io \
  sandboxes.agents.x-k8s.io \
  crunchybridgeclusters.postgres-operator.crunchydata.com \
  pgadmins.postgres-operator.crunchydata.com \
  pgupgrades.postgres-operator.crunchydata.com \
  postgresclusters.postgres-operator.crunchydata.com; do
  delete_cluster_resource_if_present "crd.apiextensions.k8s.io/$crd"
done

delete_matching_cluster_roles

if [[ "$DELETE_CERT_MANAGER" -eq 1 ]]; then
  log 'Deleting cert-manager...'
  delete_namespace_if_present cert-manager-operator
  delete_namespace_if_present cert-manager

  for crd in \
    bundles.trust.cert-manager.io \
    certificaterequests.cert-manager.io \
    certificates.cert-manager.io \
    challenges.acme.cert-manager.io \
    clusterissuers.cert-manager.io \
    issuers.cert-manager.io \
    orders.acme.cert-manager.io; do
    delete_cluster_resource_if_present "crd.apiextensions.k8s.io/$crd"
  done
else
  log 'Retaining cert-manager for reuse by create-oce.sh.'
fi

log 'Removing OCE worker labels...'
oc label nodes --all oce-role-

log 'Resetting local private OCE state...'
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
if [[ -d "$OCC_INPUT_DIRECTORY" ]]; then
  if [[ "$BACKUP_STATE" -eq 1 ]]; then
    BACKUP_PATH="${OCC_INPUT_DIRECTORY}.backup-$TIMESTAMP"
    mv "$OCC_INPUT_DIRECTORY" "$BACKUP_PATH"
    log "Moved private state to $BACKUP_PATH"
  else
    rm -rf "$OCC_INPUT_DIRECTORY"
    log "Deleted private state directory $OCC_INPUT_DIRECTORY"
  fi
else
  log 'Private state directory is absent.'
fi

if [[ -f "$SCRIPT_DIR/oce.env" ]]; then
  if [[ "$BACKUP_STATE" -eq 1 ]]; then
    mv "$SCRIPT_DIR/oce.env" "$SCRIPT_DIR/oce.env.backup-$TIMESTAMP"
    log "Moved oce.env to oce.env.backup-$TIMESTAMP"
  else
    rm -f "$SCRIPT_DIR/oce.env"
    log 'Deleted oce.env'
  fi
else
  log 'oce.env is absent.'
fi

log 'Verifying that OCE namespaces and deployments are gone...'
if oc get namespaces 2>/dev/null | grep -Eq 'openclaw|openshell|agent-sandbox|envoy-gateway'; then
  log 'OCE-related namespaces remain:'
  oc get namespaces | grep -E 'openclaw|openshell|agent-sandbox|envoy-gateway' || true
  fail 'OCE namespace cleanup did not finish cleanly.'
fi

if oc get deployments -A 2>/dev/null | grep -Eq 'openclaw|openshell|agent-sandbox'; then
  log 'OCE-related deployments remain:'
  oc get deployments -A | grep -E 'openclaw|openshell|agent-sandbox' || true
  fail 'OCE deployment cleanup did not finish cleanly.'
fi

log 'OCE reset complete.'
cat <<NEXT
The ROSA cluster was retained. Next steps:

  cd $SCRIPT_DIR
  ./create-oce.sh
  ./create-agent.sh --agent-name codex --chat

cluster.env was retained. oce.env and private OCE state were reset.
NEXT
