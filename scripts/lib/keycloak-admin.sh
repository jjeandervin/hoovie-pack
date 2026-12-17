# shellcheck shell=bash
# Shared helpers for the scripts/keycloak-*.sh admin scripts. Source, don't run.
#
# Every script changes the live hooviepack realm through the Keycloak admin CLI
# (kcadm.sh) inside the running keycloak container. Credentials are read from
# the environment first, then from .env (or ENV_FILE), and reach the container
# on stdin, never on the host command line.

# Prefer an exported value; otherwise take the last KEY=value line in the env file.
env_value() {
  local key=$1 value=""
  if [[ -n "${!key:-}" ]]; then
    value="${!key}"
  elif [[ -f "${ENV_FILE:-.env}" ]]; then
    value="$(sed -n "s/^${key}=//p" "${ENV_FILE:-.env}" | tail -n 1)"
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
  fi
  printf '%s' "$value"
}

# Fills the compose array (local stack, or production overlay with --prod).
keycloak_compose() {
  compose=(docker compose --file compose.yaml)
  if [[ "${1:-}" == "--prod" ]]; then
    compose+=(--file compose.prod.yaml)
  fi
}

# Prelude for a script that runs inside the container. It reads the admin user
# and password from the first two stdin lines, logs in, and defines kc, which
# calls kcadm.sh against the hooviepack realm's server with that session.
# shellcheck disable=SC2034
read -r -d '' KEYCLOAK_REMOTE_PRELUDE <<'REMOTE' || true
set -Eeuo pipefail
IFS= read -r admin_user
IFS= read -r admin_password
cfg="$(mktemp /tmp/kcadm.XXXXXX)"
trap 'rm -f "$cfg"' EXIT
kc() { /opt/keycloak/bin/kcadm.sh "$@" --config "$cfg"; }
kc config credentials --server http://localhost:8080 \
  --realm master --user "$admin_user" --password "$admin_password" >/dev/null
unset admin_password
REMOTE

# keycloak_run REMOTE_SCRIPT [EXTRA_STDIN_LINE...]
# Runs the prelude plus REMOTE_SCRIPT in the keycloak container. Extra lines
# follow the credentials on stdin for the remote script to read.
keycloak_run() {
  local remote=$1; shift
  local admin_user admin_password
  admin_user="$(env_value KEYCLOAK_ADMIN)"
  admin_password="$(env_value KEYCLOAK_ADMIN_PASSWORD)"
  if [[ -z "$admin_password" ]]; then
    echo "Set KEYCLOAK_ADMIN_PASSWORD (in ${ENV_FILE:-.env} or exported) to a working Keycloak admin password." >&2
    return 1
  fi
  printf '%s\n' "${admin_user:-kcadmin}" "$admin_password" "$@" \
    | "${compose[@]}" exec -T keycloak bash -c "$KEYCLOAK_REMOTE_PRELUDE
$remote"
}
