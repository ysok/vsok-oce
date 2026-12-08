#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_NAME="${AGENT_NAME:-codex}"
RAW=0
PROMPT=''

usage() {
  cat <<'USAGE'
Usage: chat-test.sh [--agent NAME] [--raw] [prompt]

Examples:
  ./chat-test.sh
  ./chat-test.sh --agent enmaas "Reply with exactly: ENMAAS_OK"
  ./chat-test.sh --raw "Reply with exactly: OK"
USAGE
}

fail_one_prompt() { echo 'ERROR: provide one prompt argument.' >&2; usage >&2; exit 2; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent) AGENT_NAME="${2:?}"; shift 2 ;;
    --raw) RAW=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) [[ -z "$PROMPT" ]] || fail_one_prompt; PROMPT="$1"; shift ;;
  esac
done
[[ -n "$PROMPT" ]] || PROMPT='Reply with exactly: OK'

# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-oce-env.sh"
load_oce_environment
[[ -f "$SCRIPT_DIR/oce.env" || -n "${OCC_URL:-}" ]] ||
  { echo 'ERROR: oce.env not found. Run create-oce.sh first.' >&2; exit 1; }
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib-agent-state.sh"
STATE_FILE="$(agent_state_file "$AGENT_NAME")"
[[ -f "$STATE_FILE" ]] || { echo "ERROR: Agent state not found for $AGENT_NAME" >&2; exit 1; }
# shellcheck disable=SC1090
source "$STATE_FILE"

for command in curl jq; do
  command -v "$command" >/dev/null 2>&1 || { echo "ERROR: missing $command" >&2; exit 1; }
done
[[ -f "$OCC_SERVICE_KEY_FILE" ]] || { echo 'ERROR: service key file not found.' >&2; exit 1; }

HEADER_FILE="$(mktemp)"; BODY_FILE="$(mktemp)"; RESPONSE_FILE="$(mktemp)"
trap 'rm -f "$HEADER_FILE" "$BODY_FILE" "$RESPONSE_FILE"' EXIT
jq -r '"x-api-key: \(.data.key)"' "$OCC_SERVICE_KEY_FILE" > "$HEADER_FILE"
jq -n --arg prompt "$PROMPT" '{messages:[{role:"user",content:$prompt}]}' > "$BODY_FILE"
if ! curl --fail-with-body --silent --show-error --max-time 660 \
  --header @"$HEADER_FILE" --header 'Content-Type: application/json' \
  --data-binary @"$BODY_FILE" "$OCC_URL/agents/$AGENT_ID/chat" > "$RESPONSE_FILE"; then
  echo 'ERROR: Chat request failed.' >&2
  cat "$RESPONSE_FILE" >&2
  exit 1
fi
if [[ "$RAW" -eq 1 ]]; then jq . "$RESPONSE_FILE"; else jq -r '.choices[0].message.content' "$RESPONSE_FILE"; fi
