#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_NAME="${AGENT_NAME:-codex}"

usage() {
  cat <<'USAGE'
Usage: occ.sh [--agent NAME] <occ arguments...>

Examples:
  ./occ.sh installation get
  ./occ.sh agent list
  ./occ.sh agent get @agent
  ./occ.sh --agent enmaas agent get @agent
  ./occ.sh --agent enmaas agent deployment-status @agent @deployment

Shortcuts:
  @agent       expands to the selected Agent ID
  @deployment  expands to the selected Agent revision ID
USAGE
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi
if [[ "${1:-}" == "--agent" ]]; then
  [[ $# -ge 2 ]] || { echo '--agent requires a name' >&2; exit 2; }
  AGENT_NAME="$2"
  shift 2
fi
[[ $# -gt 0 ]] || { usage >&2; exit 2; }

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-oce-env.sh"
load_oce_environment
[[ -f "$SCRIPT_DIR/oce.env" || -n "${OCC_URL:-}" ]] ||
  { echo 'ERROR: oce.env not found. Run create-oce.sh first.' >&2; exit 1; }
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-agent-state.sh"
STATE_FILE="$(agent_state_file "$AGENT_NAME")"
[[ -f "$STATE_FILE" ]] || { echo "ERROR: Agent state not found for $AGENT_NAME: $STATE_FILE" >&2; exit 1; }
# shellcheck disable=SC1090
source "$STATE_FILE"

OCE_REPO="${OCE_REPO:-$SCRIPT_DIR/../openclaw-enterprise}"
OCC_BIN="$OCE_REPO/deploy/rhoai/bin/occ"
[[ -x "$OCC_BIN" ]] || { echo 'ERROR: occ CLI not found.' >&2; exit 1; }

ARGS=()
for argument in "$@"; do
  case "$argument" in
    @agent) ARGS+=("$AGENT_ID") ;;
    @deployment) ARGS+=("$DEPLOYMENT_ID") ;;
    *) ARGS+=("$argument") ;;
  esac
done

exec "$OCC_BIN" --namespace "$OCC_NAMESPACE" --url "$OCC_URL" \
  --service-key-file "$OCC_SERVICE_KEY_FILE" "${ARGS[@]}"
