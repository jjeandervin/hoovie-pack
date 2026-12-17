#!/usr/bin/env bash
# Creates or updates the Google identity provider in the running hooviepack
# realm, so the Keycloak sign-in page offers "Sign in with Google".
#
# The realm JSON only seeds an empty Keycloak database, so the live realm is
# changed through the Keycloak admin CLI (kcadm.sh) inside the container.
# Safe to run again: it updates the provider when it already exists.
#
# Usage, from anywhere in the repository:
#   scripts/keycloak-google-idp.sh            # local stack (compose.yaml)
#   scripts/keycloak-google-idp.sh --prod     # production overlay as well
#   scripts/keycloak-google-idp.sh --disable  # hide Google sign-in again
#
# Reads GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, KEYCLOAK_ADMIN and
# KEYCLOAK_ADMIN_PASSWORD from the environment first, then from .env.
# Values are passed to the container on stdin, never on the host command line.
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "$script_dir/.." && pwd)"
cd "$repo_root"

compose=(docker compose --file compose.yaml)
enabled=true
for arg in "$@"; do
  case "$arg" in
    --prod) compose+=(--file compose.prod.yaml) ;;
    --disable) enabled=false ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done

env_file="${ENV_FILE:-.env}"

# Prefer an exported value; otherwise take the last KEY=value line in .env.
env_value() {
  local key=$1 value=""
  if [[ -n "${!key:-}" ]]; then
    value="${!key}"
  elif [[ -f "$env_file" ]]; then
    value="$(sed -n "s/^${key}=//p" "$env_file" | tail -n 1)"
    value="${value%\"}"; value="${value#\"}"
    value="${value%\'}"; value="${value#\'}"
  fi
  printf '%s' "$value"
}

google_client_id="$(env_value GOOGLE_CLIENT_ID)"
google_client_secret="$(env_value GOOGLE_CLIENT_SECRET)"
admin_user="$(env_value KEYCLOAK_ADMIN)"
admin_password="$(env_value KEYCLOAK_ADMIN_PASSWORD)"
admin_user="${admin_user:-kcadmin}"

if [[ "$enabled" == true && ( -z "$google_client_id" || -z "$google_client_secret" ) ]]; then
  echo "Set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET in $env_file first." >&2
  exit 1
fi
if [[ -z "$admin_password" ]]; then
  echo "Set KEYCLOAK_ADMIN_PASSWORD (in $env_file or exported) to a working Keycloak admin password." >&2
  exit 1
fi

# Runs inside the keycloak container. The first four stdin lines carry the values.
read -r -d '' remote <<'REMOTE' || true
set -Eeuo pipefail
IFS= read -r enabled
IFS= read -r google_client_id
IFS= read -r google_client_secret
IFS= read -r admin_user
IFS= read -r admin_password

kc=/opt/keycloak/bin/kcadm.sh
cfg=/tmp/kcadm-google-idp.config
trap 'rm -f "$cfg"' EXIT

"$kc" config credentials --config "$cfg" --server http://localhost:8080 \
  --realm master --user "$admin_user" --password "$admin_password" >/dev/null

if [[ "$enabled" != true ]]; then
  "$kc" update identity-provider/instances/google -r hooviepack --config "$cfg" -s enabled=false
  echo "Google sign-in disabled in the hooviepack realm."
  exit 0
fi

settings=(
  -s enabled=true
  # Google only returns verified addresses, so new Google users start verified.
  -s trustEmail=true
  -s storeToken=false
  # The default flow links an existing account only after its password is entered.
  -s 'firstBrokerLoginFlowAlias=first broker login'
  -s "config.clientId=$google_client_id"
  -s "config.clientSecret=$google_client_secret"
  -s config.syncMode=IMPORT
  -s config.useJwksUrl=true
  -s config.guiOrder=1
)

if "$kc" get identity-provider/instances/google -r hooviepack --config "$cfg" >/dev/null 2>&1; then
  "$kc" update identity-provider/instances/google -r hooviepack --config "$cfg" "${settings[@]}"
  echo "Google sign-in updated in the hooviepack realm."
else
  "$kc" create identity-provider/instances -r hooviepack --config "$cfg" \
    -s alias=google -s providerId=google -s displayName=Google "${settings[@]}"
  echo "Google sign-in added to the hooviepack realm."
fi
REMOTE

printf '%s\n' "$enabled" "$google_client_id" "$google_client_secret" "$admin_user" "$admin_password" \
  | "${compose[@]}" exec -T keycloak bash -c "$remote"
