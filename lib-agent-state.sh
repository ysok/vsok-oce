# shellcheck shell=bash
# Return the private state file for an Agent name.
# The first two cases preserve state created by earlier versions of this runbook.
agent_state_file() {
  case "$1" in
    vsok-codex) printf '%s\n' "$OCC_INPUT_DIRECTORY/agent.env" ;;
    vsok-enmaas) printf '%s\n' "$OCC_INPUT_DIRECTORY/enmaas-agent.env" ;;
    *) printf '%s\n' "$OCC_INPUT_DIRECTORY/agents/$1.env" ;;
  esac
}
