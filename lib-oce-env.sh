# shellcheck shell=bash
# Load private configuration and generated OCE state while preserving explicit
# per-user overrides for shared installations.
load_oce_environment() {
  local config_file
  # shellcheck disable=SC1090
  for config_file in config.env secrets.env; do
    if [[ -f "$SCRIPT_DIR/$config_file" ]]; then
      set -a
      # shellcheck disable=SC1091
      source "$SCRIPT_DIR/$config_file"
      set +a
    fi
  done

  local override_service_key="${OCC_SERVICE_KEY_FILE:-}"
  local override_namespace="${OCC_NAMESPACE:-}"
  local override_repo="${OCE_REPO:-}"
  local override_input_directory="${OCC_INPUT_DIRECTORY:-}"
  local override_url="${OCC_URL:-}"

  # shellcheck disable=SC1090
  for config_file in cluster.env oce.env; do
    if [[ -f "$SCRIPT_DIR/$config_file" ]]; then
      set -a
      # shellcheck disable=SC1091
      source "$SCRIPT_DIR/$config_file"
      set +a
    fi
  done

  OCC_SERVICE_KEY_FILE="${override_service_key:-${OCC_SERVICE_KEY_FILE:-}}"
  OCC_NAMESPACE="${override_namespace:-${OCC_NAMESPACE:-}}"
  OCE_REPO="${override_repo:-${OCE_REPO:-}}"
  OCC_INPUT_DIRECTORY="${override_input_directory:-${OCC_INPUT_DIRECTORY:-}}"
  OCC_URL="${override_url:-${OCC_URL:-}}"
}
