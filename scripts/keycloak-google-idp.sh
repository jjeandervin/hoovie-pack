#!/usr/bin/env bash
# Creates or updates the Google identity provider in the running hooviepack
# realm, so the Keycloak sign-in page offers "Sign in with Google".
#
# The realm JSON only seeds an empty Keycloak database, so the live realm is
# changed through the Keycloak admin CLI (kcadm.sh) inside the container.
# Safe to run again: it updates the provider when it already exists. When sign-up
# approval is set up (scripts/keycloak-signup-approval.sh), new Google accounts
# need approval too.
#
# Usage, from anywhere in the repository:
#   scripts/keycloak-google-idp.sh            # local stack (compose.yaml)
#   scripts/keycloak-google-idp.sh --prod     # production overlay as well
#   scripts/keycloak-google-idp.sh --disable  # hide Google sign-in again
#
# Reads GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, KEYCLOAK_ADMIN and
# KEYCLOAK_ADMIN_PASSWORD from the environment first, then from .env.
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/.."
# shellcheck source=scripts/lib/keycloak-admin.sh
source "$script_dir/lib/keycloak-admin.sh"

prod=""
enabled=true
for arg in "$@"; do
  case "$arg" in
    --prod) prod=--prod ;;
    --disable) enabled=false ;;
    *) echo "Unknown argument: $arg" >&2; exit 2 ;;
  esac
done
keycloak_compose "$prod"

google_client_id="$(env_value GOOGLE_CLIENT_ID)"
google_client_secret="$(env_value GOOGLE_CLIENT_SECRET)"
if [[ "$enabled" == true && ( -z "$google_client_id" || -z "$google_client_secret" ) ]]; then
  echo "Set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET in ${ENV_FILE:-.env} first." >&2
  exit 1
fi

read -r -d '' remote <<'REMOTE' || true
IFS= read -r enabled
IFS= read -r google_client_id
IFS= read -r google_client_secret
r=(-r hooviepack)

if [[ "$enabled" != true ]]; then
  kc update identity-provider/instances/google "${r[@]}" -s enabled=false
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
if kc get authentication/flows "${r[@]}" --fields alias --format csv --noquotes | grep -Fxq post-login-approval; then
  settings+=(-s postBrokerLoginFlowAlias=post-login-approval)
fi

if kc get identity-provider/instances/google "${r[@]}" >/dev/null 2>&1; then
  kc update identity-provider/instances/google "${r[@]}" "${settings[@]}"
  echo "Google sign-in updated in the hooviepack realm."
else
  kc create identity-provider/instances "${r[@]}" \
    -s alias=google -s providerId=google -s displayName=Google "${settings[@]}"
  echo "Google sign-in added to the hooviepack realm."
fi
REMOTE

keycloak_run "$remote" "$enabled" "$google_client_id" "$google_client_secret"
