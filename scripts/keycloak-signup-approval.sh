#!/usr/bin/env bash
# Sign-up approval for the hooviepack realm. Anyone can still create an account
# (password registration or Google), but it cannot sign in until an admin
# approves it by giving it the realm role "approved".
#
# Usage, from anywhere in the repository (add --prod for the production overlay):
#   scripts/keycloak-signup-approval.sh setup [--prod]
#       Creates the role and the approval flows and switches the realm to them.
#       The first run also approves every account that already exists, so
#       nobody is locked out. Safe to re-run; later runs approve nobody.
#   scripts/keycloak-signup-approval.sh pending [--prod]
#       Lists accounts waiting for approval. Prints nothing when there are none.
#   scripts/keycloak-signup-approval.sh approve USERNAME_OR_EMAIL [--prod]
#       Approves one account. The person can then sign in.
#
# Reads KEYCLOAK_ADMIN and KEYCLOAK_ADMIN_PASSWORD from the environment or .env.
# To reject a sign-up, delete the user in the admin console (Users).
set -Eeuo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$script_dir/.."
# shellcheck source=scripts/lib/keycloak-admin.sh
source "$script_dir/lib/keycloak-admin.sh"

command=${1:-}
shift || true
target=""
prod=""
for arg in "$@"; do
  case "$arg" in
    --prod) prod=--prod ;;
    -*) echo "Unknown option: $arg" >&2; exit 2 ;;
    *) target=$arg ;;
  esac
done
keycloak_compose "$prod"

read -r -d '' setup_remote <<'REMOTE' || true
r=(-r hooviepack)

flow_exists() {
  kc get authentication/flows "${r[@]}" --fields alias --format csv --noquotes | grep -Fxq "$1"
}

# Flow aliases can contain spaces, which kcadm does not encode in paths.
path() { printf '%s' "${1// /%20}"; }

# Prints "id,authenticationConfig" of the execution or subflow directly inside
# flow $1 whose display name is $2, or nothing when there is none.
child() {
  kc get "authentication/flows/$(path "$1")/executions" "${r[@]}" \
    --fields id,displayName,level,authenticationConfig --format csv --noquotes \
    | while IFS=, read -r id name level config; do
        if [[ "$level" == 0 && "$name" == "$2" ]]; then echo "$id,$config"; fi
      done | tail -n 1
}

# Sets requirement $3 and priority $4 (lower runs first) of execution $2 in flow $1.
set_requirement() {
  kc update "authentication/flows/$(path "$1")/executions" "${r[@]}" \
    -b "{\"id\":\"$2\",\"requirement\":\"$3\",\"priority\":$4}"
}

# Adds provider $2 (display name $3) to flow $1 as REQUIRED at priority $4 with
# config $5 (JSON), skipping whatever already exists so an interrupted run can
# simply be repeated.
add_step() {
  local flow=$1 provider=$2 name=$3 priority=$4 config=$5 found id
  found="$(child "$flow" "$name")"
  if [[ -z "$found" ]]; then
    kc create "authentication/flows/$(path "$flow")/executions/execution" "${r[@]}" -s "provider=$provider"
    found="$(child "$flow" "$name")"
  fi
  id="${found%%,*}"
  set_requirement "$flow" "$id" REQUIRED "$priority"
  if [[ -n "$config" && -z "${found#*,}" ]]; then
    kc create "authentication/executions/$id/config" "${r[@]}" -b "$config"
  fi
}

# Adds a conditional subflow named $2 to flow $1: when the user lacks the
# "approved" role, deny access with the theme's accountPendingApproval message.
add_gate() {
  local parent=$1 gate=$2 found
  found="$(child "$parent" "$gate")"
  if [[ -z "$found" ]]; then
    kc create "authentication/flows/$(path "$parent")/executions/flow" "${r[@]}" \
      -s "alias=$gate" -s type=basic-flow -s provider=registration-page-form \
      -s 'description=Stops sign-in until the account has the approved role'
    found="$(child "$parent" "$gate")"
  fi
  # Last in the parent flow, after the user is known.
  set_requirement "$parent" "${found%%,*}" CONDITIONAL 1000
  add_step "$gate" conditional-user-role "Condition - user role" 10 \
    "{\"alias\":\"$gate not approved\",\"config\":{\"condUserRole\":\"approved\",\"negate\":\"true\"}}"
  add_step "$gate" deny-access-authenticator "Deny access" 20 \
    "{\"alias\":\"$gate message\",\"config\":{\"denyErrorMessage\":\"accountPendingApproval\"}}"
}

if ! kc get roles/approved "${r[@]}" >/dev/null 2>&1; then
  kc create roles "${r[@]}" -s name=approved \
    -s 'description=Approved by an admin. Accounts without it cannot sign in.'
  count=0
  while IFS= read -r username; do
    [[ -n "$username" ]] || continue
    kc add-roles "${r[@]}" --uusername "$username" --rolename approved
    count=$((count + 1))
  done < <(kc get users "${r[@]}" -q max=100000 --fields username --format csv --noquotes)
  echo "Created the approved role and approved $count existing account(s)."
fi

# Password sign-in. Cookie (SSO) sign-in skips this, but a pending account
# never gets a session to begin with.
flow_exists browser-approval ||
  kc create authentication/flows/browser/copy "${r[@]}" -s newName=browser-approval
add_gate "browser-approval forms" "browser-approval gate"

# Password registration: the account is created, then the person sees the message.
flow_exists registration-approval ||
  kc create authentication/flows/registration/copy "${r[@]}" -s newName=registration-approval
add_gate registration-approval "registration-approval gate"

# Runs after every Google (or other identity provider) sign-in, new or returning.
flow_exists post-login-approval ||
  kc create authentication/flows "${r[@]}" -s alias=post-login-approval -s providerId=basic-flow \
    -s topLevel=true -s builtIn=false -s 'description=Runs after identity provider sign-in'
add_gate post-login-approval "post-login-approval gate"
# A flow whose only step is a skipped condition fails, so approved accounts
# need a step that always succeeds after the gate.
add_step post-login-approval allow-access-authenticator "Allow access" 2000 ""

kc update realms/hooviepack -s browserFlow=browser-approval -s registrationFlow=registration-approval

while IFS= read -r alias; do
  [[ -n "$alias" ]] || continue
  kc update "identity-provider/instances/$alias" "${r[@]}" -s postBrokerLoginFlowAlias=post-login-approval
  echo "Identity provider $alias now needs approval too."
done < <(kc get identity-provider/instances "${r[@]}" --fields alias --format csv --noquotes)

echo "Sign-up approval is on for the hooviepack realm."
REMOTE

read -r -d '' pending_remote <<'REMOTE' || true
r=(-r hooviepack)
approved="$(kc get roles/approved/users "${r[@]}" -q max=100000 --fields username --format csv --noquotes)"
printed=false
while IFS=, read -r id username email created; do
  [[ -n "$username" ]] || continue
  if grep -Fxq -- "$username" <<<"$approved"; then continue; fi
  via="password"
  if [[ -n "$(kc get "users/$id/federated-identity" "${r[@]}" --fields identityProvider --format csv --noquotes)" ]]; then
    via="$(kc get "users/$id/federated-identity" "${r[@]}" --fields identityProvider --format csv --noquotes | paste -sd ' ' -)"
  fi
  if [[ "$printed" == false ]]; then
    echo "Waiting for approval (username, email, signed up, via):"
    printed=true
  fi
  echo "  $username  ${email:-no email}  $(date -u -d "@$((created / 1000))" '+%Y-%m-%d %H:%M UTC')  $via"
done < <(kc get users "${r[@]}" -q max=100000 --fields id,username,email,createdTimestamp --format csv --noquotes)
if [[ "$printed" == false ]]; then echo "No accounts are waiting for approval." >&2; fi
REMOTE

read -r -d '' approve_remote <<'REMOTE' || true
r=(-r hooviepack)
IFS= read -r who
if [[ "$who" == *@* ]]; then
  username="$(kc get users "${r[@]}" -q "email=$who" -q exact=true --fields username --format csv --noquotes | head -n 1)"
else
  username="$(kc get users "${r[@]}" -q "username=$who" -q exact=true --fields username --format csv --noquotes | head -n 1)"
fi
if [[ -z "$username" ]]; then
  echo "No account with username or email $who." >&2
  exit 1
fi
kc add-roles "${r[@]}" --uusername "$username" --rolename approved
echo "Approved $username. They can sign in now."
REMOTE

case "$command" in
  setup) keycloak_run "$setup_remote" ;;
  pending) keycloak_run "$pending_remote" ;;
  approve)
    if [[ -z "$target" ]]; then echo "Usage: $0 approve USERNAME_OR_EMAIL [--prod]" >&2; exit 2; fi
    keycloak_run "$approve_remote" "$target"
    ;;
  *)
    echo "Usage: $0 setup|pending|approve USERNAME_OR_EMAIL [--prod]" >&2
    exit 2
    ;;
esac
