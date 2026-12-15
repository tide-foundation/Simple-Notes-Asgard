#!/usr/bin/env bash
# First-time setup for the Notes app on HOSTED TideCloak (Skycloak).
#
# It walks you through each step: licence check, Skycloak login, cluster creation, realm
# licensing, the admin account (you link it in a browser), and the adapter configs the app needs.
# Safe to re-run: finished steps are recorded in scripts/.state/ and skipped.
#
#   ./scripts/init.sh
#
# Needs: bash, curl, jq, node/npm, dotnet 10 SDK.

set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
STATE_DIR="$ROOT/scripts/.state"
mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"

for bin in curl jq npm dotnet; do
  command -v "$bin" >/dev/null 2>&1 || { echo "ERROR: '$bin' is required. Install it and run again." >&2; exit 1; }
done

[ -f .env ] && { set -a; . ./.env; set +a; }
. "$ROOT/scripts/lib/skycloak.sh"

BASE_REALM="${REALM_NAME:-notes}"
APP_ORIGIN="${APP_ORIGIN:-http://localhost:3000}"
FRONTEND_CLIENT="notes-web"       # public: the browser logs in with this
BACKEND_CLIENT="notes-api"        # confidential: the ASP.NET server acts for users with this
CLUSTER_NAME="${CLUSTER_NAME:-notes-app}"
PACK_TEMPLATE="$ROOT/.tide-pack/templates/shared/realm.json.template"

# ---------------------------------------------------------------------------------------------
# 1. Licence email and Terms & Conditions. Only the person running this may answer them.
# ---------------------------------------------------------------------------------------------
valid_email() {
  [[ "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || return 1
  case "$1" in *example.*|*placeholder*|*'you@'*|*test@test*) return 1 ;; esac
  return 0
}

check_licence() {
  if [ -z "${TIDE_LICENSE_EMAIL:-}" ] || [ "${TIDE_TERMS_ACCEPTED:-}" != "yes" ]; then
    if [ -t 0 ]; then
      echo
      echo "Setting up a Tide realm licenses it to an email address, under Tide's Terms & Conditions:"
      echo "  https://tide.org/legal"
      echo
      if [ -z "${TIDE_LICENSE_EMAIL:-}" ]; then
        read -r -p "Which email address should manage your Tide licence? " TIDE_LICENSE_EMAIL
      fi
      if [ "${TIDE_TERMS_ACCEPTED:-}" != "yes" ]; then
        read -r -p "Do you agree to Tide's Terms & Conditions? (yes/no) " answer
        [ "$answer" = yes ] && TIDE_TERMS_ACCEPTED=yes
      fi
      # Remember the answers so a re-run does not ask again (.env is gitignored).
      if [ -n "${TIDE_LICENSE_EMAIL:-}" ] && [ "${TIDE_TERMS_ACCEPTED:-}" = yes ]; then
        touch .env
        grep -v -E '^(TIDE_LICENSE_EMAIL|TIDE_TERMS_ACCEPTED)=' .env > .env.tmp || true
        { cat .env.tmp; echo "TIDE_LICENSE_EMAIL=$TIDE_LICENSE_EMAIL"; echo "TIDE_TERMS_ACCEPTED=yes"; } > .env
        rm -f .env.tmp
      fi
    fi
  fi

  if [ -z "${TIDE_LICENSE_EMAIL:-}" ] || [ "${TIDE_TERMS_ACCEPTED:-}" != "yes" ]; then
    echo "Refusing to run: a licence email and agreement to the Terms & Conditions (https://tide.org/legal) are required." >&2
    echo "Run this in a terminal to answer, or set TIDE_LICENSE_EMAIL and TIDE_TERMS_ACCEPTED=yes in .env." >&2
    exit 2
  fi
  valid_email "$TIDE_LICENSE_EMAIL" || { echo "Refusing to run: '$TIDE_LICENSE_EMAIL' is not a real email address." >&2; exit 2; }
  export TIDE_LICENSE_EMAIL
  say "Licence email: $TIDE_LICENSE_EMAIL. Terms & Conditions accepted."
}

check_licence

# Which realm this deployment uses. Recorded in scripts/.state/realm-name, so re-runs keep it.
REALM="$(resolve_realm "$BASE_REALM")"
export REALM
say "Realm: $REALM"

# ---------------------------------------------------------------------------------------------
# 2. Pack templates (the realm template and the Tide scripts), kept out of git.
# ---------------------------------------------------------------------------------------------
if [ ! -f "$PACK_TEMPLATE" ]; then
  say "Fetching the Tide pack templates into .tide-pack/"
  mkdir -p "$ROOT/.tide-pack"
  curl -fsSL "https://mcp.tide.org/pack/templates.tgz" | tar -xz -C "$ROOT/.tide-pack" \
    || die "Could not download the Tide pack templates."
fi
grep -qxF '.tide-pack/' .gitignore 2>/dev/null || echo '.tide-pack/' >> .gitignore

# ---------------------------------------------------------------------------------------------
# 3. Skycloak account and API key.
# ---------------------------------------------------------------------------------------------
ensure_api_key

# ---------------------------------------------------------------------------------------------
# 4. Cluster: newest TideCloak Skycloak offers, then wait until it is available.
# ---------------------------------------------------------------------------------------------
VERSION="$(latest_version)" || exit 1
say "Newest TideCloak Skycloak offers: $VERSION"
create_cluster "$CLUSTER_NAME" "$VERSION"
wait_available
load_cluster_credentials
say "TideCloak is available at $TIDECLOAK_URL"

tc GET "/admin/realms/master"
[ "$TC_CODE" = 200 ] || die "Cannot reach the cluster's admin API (HTTP $TC_CODE). Check the cluster in Skycloak."

# ---------------------------------------------------------------------------------------------
# 5. Realm. Created from the pack template if it is not there yet.
# ---------------------------------------------------------------------------------------------
if realm_exists "$REALM"; then
  echo "  realm '$REALM' already exists"
else
  say "Creating realm '$REALM' from the pack template"
  rendered="$STATE_DIR/$REALM-realm.json"
  sed -e "s|REALM_NAME|$REALM|g" -e "s|CLIENT_NAME|$FRONTEND_CLIENT|g" -e "s|CLIENT_APP_URL|$APP_ORIGIN|g" \
      "$PACK_TEMPLATE" > "$rendered"
  tc POST /admin/realms -H "Content-Type: application/json" --data-binary "@$rendered"
  gov_ok "$TC_CODE" || die "Creating the realm failed (HTTP $TC_CODE): $TC_BODY"
  rm -f "$rendered"
fi

# ---------------------------------------------------------------------------------------------
# 6. Licensing. A failed setUpTideRealm on a realm that already has a Tide identity provider is a
#    half-set-up realm from an earlier attempt. Retrying it never works (REALM_SETUP_FAILED), so
#    the script moves to a fresh realm name and restarts. The old realm is left alone for you to delete.
# ---------------------------------------------------------------------------------------------
if ! stage_done licensed; then
  attempt=1
  while :; do
    say "Licensing realm '$REALM' to $TIDE_LICENSE_EMAIL (setUpTideRealm, attempt $attempt)"
    tc POST "/admin/realms/$REALM/vendorResources/setUpTideRealm" \
      -H "Content-Type: application/x-www-form-urlencoded" \
      --data-urlencode "email=$TIDE_LICENSE_EMAIL" --data-urlencode "isRagnarokEnabled=true"
    case "$TC_CODE" in 2??) licensed=1 ;; *) licensed=0 ;; esac
    if [ "$licensed" = 1 ] && [[ "$TC_BODY" != *NEED_PAYMENT* ]]; then
      break
    fi
    [ "$TC_CODE" != 303 ] || die "setUpTideRealm returned 303 (paid checkout). No free licence was issued."
    [[ "$TC_BODY" == *NEED_PAYMENT* ]] && die "The realm is NOT licensed (NEED_PAYMENT). Check the licence email."

    if [[ "$TC_BODY" == *REALM_SETUP_FAILED* ]]; then
      tc GET "/admin/realms/$REALM/identity-provider/instances/tide"
      if [ "$TC_CODE" = 200 ]; then
        # Half set up by an earlier attempt. Retrying here cannot succeed: move to a fresh realm.
        NEW_REALM="$(next_free_realm "$BASE_REALM")" || exit 1
        warn "Realm '$REALM' was left half set up by an earlier attempt (its Tide identity provider exists, but licensing never completed)."
        warn "Leaving it in place (delete it in the admin console when you no longer need it) and continuing in '$NEW_REALM'."
        record_realm "$NEW_REALM"
        exec bash "$0" "$@"
      fi
      if [ "$attempt" -lt 3 ]; then
        warn "setUpTideRealm reported REALM_SETUP_FAILED. Waiting 30 seconds and retrying (Tide asks for a retry)."
        attempt=$((attempt + 1)); sleep 30; continue
      fi
    fi
    die "setUpTideRealm failed (HTTP $TC_CODE): $TC_BODY"
  done
  stage_mark licensed
fi

# ---------------------------------------------------------------------------------------------
# 7. IGA in Tide governance mode. From here on, governed writes are change requests.
# ---------------------------------------------------------------------------------------------
if ! stage_done iga; then
  say "Turning on IGA in Tide mode"
  tc GET "/admin/realms/$REALM"
  tc PUT "/admin/realms/$REALM" -H "Content-Type: application/json" \
    --data-binary "$(jq '.attributes = ((.attributes // {}) + {"iga.attestor":"tide"})' <<<"$TC_BODY")"
  gov_ok "$TC_CODE" || die "Setting iga.attestor failed (HTTP $TC_CODE): $TC_BODY"

  tc GET "/admin/realms/$REALM"
  if [ "$(jq -r '.attributes.isIGAEnabled // "false"' <<<"$TC_BODY" | tr '[:upper:]' '[:lower:]')" != "true" ]; then
    # toggle-iga is a flip on current TideCloak: call it once, only when IGA is off.
    tc POST "/admin/realms/$REALM/tide-admin/toggle-iga" \
      -H "Content-Type: application/x-www-form-urlencoded" --data-urlencode "isIGAEnabled=true"
    case "$TC_BODY" in *'"enabled":true'*) : ;; *) die "toggle-iga did not report enabled=true: $TC_BODY" ;; esac
  fi
  approve_all_pending
  stage_mark iga
fi

# ---------------------------------------------------------------------------------------------
# 8. Clients and realm roles the app needs. Each governed write is approved, then checked.
# ---------------------------------------------------------------------------------------------
if ! stage_done clients; then
  say "Creating the backend client $BACKEND_CLIENT (tide-mtls, token exchange)"
  tc GET "/admin/realms/$REALM/clients?clientId=$BACKEND_CLIENT"
  if [ "$(jq 'length' <<<"$TC_BODY")" = "0" ]; then
    tc POST "/admin/realms/$REALM/clients" -H "Content-Type: application/json" -d "$(jq -nc --arg id "$BACKEND_CLIENT" '{
      clientId:$id, name:$id, enabled:true, publicClient:false, protocol:"openid-connect",
      clientAuthenticatorType:"tide-mtls", standardFlowEnabled:false, directAccessGrantsEnabled:false,
      serviceAccountsEnabled:false, fullScopeAllowed:true,
      attributes:{"standard.token.exchange.enabled":"true"}}')"
    gov_ok "$TC_CODE" || die "Creating $BACKEND_CLIENT failed (HTTP $TC_CODE): $TC_BODY"
  fi
  approve_all_pending

  say "Adding the audience mapper so $FRONTEND_CLIENT tokens carry $BACKEND_CLIENT"
  tc GET "/admin/realms/$REALM/clients?clientId=$FRONTEND_CLIENT"
  FE_UUID="$(jq -r '.[0].id // empty' <<<"$TC_BODY")"
  [ -n "$FE_UUID" ] || die "Client $FRONTEND_CLIENT is missing from the pack realm template."
  tc GET "/admin/realms/$REALM/clients/$FE_UUID/protocol-mappers/models"
  if ! jq -e --arg b "$BACKEND_CLIENT" 'any(.[]; .config["included.client.audience"]==$b)' <<<"$TC_BODY" >/dev/null; then
    tc POST "/admin/realms/$REALM/clients/$FE_UUID/protocol-mappers/models" -H "Content-Type: application/json" -d "$(jq -nc --arg b "$BACKEND_CLIENT" '{
      name:($b+"-audience"), protocol:"openid-connect", protocolMapper:"oidc-audience-mapper",
      config:{"included.client.audience":$b,"access.token.claim":"true","id.token.claim":"false","introspection.token.claim":"true"}}')"
    gov_ok "$TC_CODE" || die "Adding the audience mapper failed (HTTP $TC_CODE): $TC_BODY"
  fi
  approve_all_pending

  say "Creating realm roles for the app and for Tide's lock contract"
  for role in notes-user notes-admin _tide_notes.encrypt _tide_notes.decrypt; do
    tc GET "/admin/realms/$REALM/roles/$(jq -rn --arg v "$role" '$v|@uri')"
    if [ "$TC_CODE" != 200 ]; then
      tc POST "/admin/realms/$REALM/roles" -H "Content-Type: application/json" -d "$(jq -nc --arg n "$role" '{name:$n}')"
      gov_ok "$TC_CODE" || die "Creating role $role failed (HTTP $TC_CODE): $TC_BODY"
    fi
  done
  approve_all_pending
  stage_mark clients
fi

# ---------------------------------------------------------------------------------------------
# 9. The admin account. The admin links their Tide account in a browser (invite link).
# ---------------------------------------------------------------------------------------------
if ! stage_done user; then
  # Idempotent: an earlier run may have created the user and then stopped before this stage finished.
  tc GET "/admin/realms/$REALM/users?username=admin"
  USER_ID="$(jq -r '.[0].id // empty' <<<"$TC_BODY")"
  if [ -n "$USER_ID" ]; then
    echo "  admin user already exists; reusing it"
  else
    say "Creating the admin user"
    gov_write POST "/admin/realms/$REALM/users" -H "Content-Type: application/json" -d "$(jq -nc --arg e "$TIDE_LICENSE_EMAIL" '{
      username:"admin", email:$e, firstName:"Admin", lastName:"User", enabled:true, emailVerified:false,
      attributes:{tideInvitable:["true"]}}')"
    gov_ok "$TC_CODE" || die "Creating the admin user failed (HTTP $TC_CODE): $TC_BODY"
    approve_all_pending
    tc GET "/admin/realms/$REALM/users?username=admin"
    USER_ID="$(jq -r '.[0].id // empty' <<<"$TC_BODY")"
    [ -n "$USER_ID" ] || die "Admin user not found after creation."
  fi
  echo "$USER_ID" > "$STATE_DIR/$REALM.admin-user-id"

  # Commit any role grant an earlier run left pending, so it does not block this one.
  approve_all_pending

  # The app's roles, and the Tide roles that let this user lock and unlock. Assigned while still
  # first-admin mode, because later governed writes need an enclave approval.
  ROLE_REPS="[]"
  for role in notes-user notes-admin _tide_notes.encrypt _tide_notes.decrypt; do
    tc GET "/admin/realms/$REALM/roles/$(jq -rn --arg v "$role" '$v|@uri')"
    [ "$TC_CODE" = 200 ] || die "Role $role is missing (HTTP $TC_CODE)."
    ROLE_REPS="$(jq -c --argjson r "$TC_BODY" '. + [$r]' <<<"$ROLE_REPS")"
  done

  # One role at a time: each grant can become its own change request. Roles the admin already holds
  # (from an earlier run) are skipped, so a re-run does not request the same grant twice.
  while read -r role_rep; do
    role_name="$(jq -r '.name' <<<"$role_rep")"
    tc GET "/admin/realms/$REALM/users/$USER_ID/role-mappings/realm"
    if jq -e --arg n "$role_name" 'any(.[]; .name==$n)' <<<"$TC_BODY" >/dev/null; then
      echo "  $role_name already granted"
      continue
    fi
    gov_write POST "/admin/realms/$REALM/users/$USER_ID/role-mappings/realm" -H "Content-Type: application/json" -d "[$role_rep]"
    gov_ok "$TC_CODE" || die "Granting $role_name to the admin failed (HTTP $TC_CODE): $TC_BODY"
    approve_all_pending
  done < <(jq -c '.[]' <<<"$ROLE_REPS")
  stage_mark user
fi
USER_ID="$(cat "$STATE_DIR/$REALM.admin-user-id")"

tc GET "/admin/realms/$REALM/users/$USER_ID"
ALREADY_LINKED="$(jq -r '.attributes.tideUserKey[0] // empty' <<<"$TC_BODY")"
if ! stage_done linked && [ -n "$ALREADY_LINKED" ]; then
  echo "  admin account already linked; not creating a new invite link"
fi

if ! stage_done linked; then
  if [ -z "$ALREADY_LINKED" ]; then
    tc POST "/admin/realms/$REALM/tideAdminResources/get-required-action-link?userId=$USER_ID&lifespan=43200" \
    -H "Content-Type: application/json" -d '["link-tide-account-action"]'
  [ "$TC_CODE" = 200 ] || die "Could not create the invite link (HTTP $TC_CODE): $TC_BODY"
  INVITE_LINK="$(jq -r '.' <<<"$TC_BODY" 2>/dev/null || printf '%s' "$TC_BODY")"
  echo
  echo "============================================================"
  echo "Open this link in a browser to link your admin Tide account:"
  echo "  $INVITE_LINK"
  echo "The link expires in 12 hours."
  echo "============================================================"
  echo
  if [ -t 0 ]; then
    read -r -p "Press Enter once you have finished linking the account... " _
  fi
  echo "Waiting for the account to be linked (checks every 5 seconds, 30 minutes max)..."
  deadline=$(( $(date +%s) + 1800 ))
  while :; do
    tc GET "/admin/realms/$REALM/users/$USER_ID"
    KEY="$(jq -r '.attributes.tideUserKey[0] // empty' <<<"$TC_BODY")"
    [ -n "$KEY" ] && break
    [ "$(date +%s)" -lt "$deadline" ] || die "Account not linked in time. Run scripts/init.sh again to resume."
    sleep 5
  done
  echo "  account linked"
  fi
  approve_all_pending

  say "Pointing the Tide identity provider at this realm's admin console and signing its settings"
  tc GET "/admin/realms/$REALM/identity-provider/instances/tide"
  UPDATED="$(jq --arg d "$TIDECLOAK_URL/realms/$REALM/tide-console/" '.config.CustomAdminUIDomain=$d' <<<"$TC_BODY")"
  tc PUT "/admin/realms/$REALM/identity-provider/instances/tide" -H "Content-Type: application/json" -d "$UPDATED"
  gov_ok "$TC_CODE" || die "Updating the Tide identity provider failed (HTTP $TC_CODE)"
  tc POST "/admin/realms/$REALM/vendorResources/sign-idp-settings"
  [ "$TC_CODE" = 200 ] || die "Signing the Tide IdP settings failed (HTTP $TC_CODE): $TC_BODY"
  approve_all_pending
  stage_mark linked
fi

# ---------------------------------------------------------------------------------------------
# 10. Grant tide-realm-admin LAST. This flips the realm from first-admin to multi-admin, after which
#     no governed change can be approved from a script. Everything above must already be done.
# ---------------------------------------------------------------------------------------------
if ! stage_done granted; then
  say "Granting tide-realm-admin to the admin (final step for governed changes)"
  tc GET "/admin/realms/$REALM/clients?clientId=realm-management"
  RM_UUID="$(jq -r '.[0].id // empty' <<<"$TC_BODY")"
  [ -n "$RM_UUID" ] || die "realm-management client not found"
  tc GET "/admin/realms/$REALM/clients/$RM_UUID/roles/tide-realm-admin"
  [ "$TC_CODE" = 200 ] || die "tide-realm-admin role not found (HTTP $TC_CODE)"
  ROLE_JSON="$TC_BODY"
  tc POST "/admin/realms/$REALM/users/$USER_ID/role-mappings/clients/$RM_UUID" \
    -H "Content-Type: application/json" -d "[$ROLE_JSON]"
  gov_ok "$TC_CODE" || die "Granting tide-realm-admin failed (HTTP $TC_CODE): $TC_BODY"
  approve_all_pending
  stage_mark granted
fi

# ---------------------------------------------------------------------------------------------
# 11. Adapter configs for the two clients. These carry the realm's PUBLIC verification key.
# ---------------------------------------------------------------------------------------------
export_adapter() { # export_adapter CLIENT_ID -> adapter JSON on stdout
  tc GET "/admin/realms/$REALM/clients?clientId=$1"
  local uuid; uuid="$(jq -r '.[0].id // empty' <<<"$TC_BODY")"
  [ -n "$uuid" ] || die "Client $1 not found"
  tc GET "/admin/realms/$REALM/vendorResources/get-installations-provider?clientId=$uuid&providerId=keycloak-oidc-keycloak-json"
  jq -e 'has("jwk") and has("vendorId") and has("homeOrkUrl")' <<<"$TC_BODY" >/dev/null \
    || die "Adapter for $1 has no jwk/vendorId/homeOrkUrl: licensing did not complete."
  printf '%s' "$TC_BODY"
}

say "Writing the adapter configs"
export_adapter "$FRONTEND_CLIENT" > "$ROOT/client/src/tidecloak.json"
export_adapter "$BACKEND_CLIENT" | jq '{Keycloak: .}' > "$ROOT/server/appsettings.Tide.json"
chmod 600 "$ROOT/server/appsettings.Tide.json"

# ---------------------------------------------------------------------------------------------
# 12. Build the frontend into the server, and check the server compiles.
# ---------------------------------------------------------------------------------------------
say "Building the web client"
( cd "$ROOT/client" && npm install --no-audit --no-fund && npm run build ) || die "Client build failed."

say "Building the server"
( cd "$ROOT/server" && dotnet build -nologo ) || die "Server build failed."

# ---------------------------------------------------------------------------------------------
# 12. Certificate approval. The backend asks TideCloak for its certificates the first time it
#     starts. Until an admin approves those requests in the admin console, the app cannot lock or
#     unlock anything. This stage starts the backend once, shows exactly what to approve, and waits.
# ---------------------------------------------------------------------------------------------
CONSOLE_URL="$TIDECLOAK_URL/admin/$REALM/console/"

cert_requests_pending() { # prints "id actionType" for each pending certificate request
  pending_crs | grep -E ' (REQUEST_SERVER_CERT|REQUEST_REALM_CERT)$' || true
}

describe_cert_request() {
  case "$1" in
    REQUEST_SERVER_CERT) echo "Server certificate for the backend (client $BACKEND_CLIENT)" ;;
    REQUEST_REALM_CERT)  echo "Realm certificate (lets the backend use this realm's Tide keys)" ;;
    *)                   echo "$1" ;;
  esac
}

if ! stage_done certs-approved; then
  say "Starting the backend once so it requests its certificates from TideCloak"
  ( cd "$ROOT/server" && exec dotnet bin/Debug/net10.0/NotesApp.Server.dll --urls http://localhost:3999 ) \
    > "$STATE_DIR/backend-enroll.log" 2>&1 &
  BACKEND_PID=$!
  trap 'kill "$BACKEND_PID" 2>/dev/null' EXIT

  echo "Waiting for the certificate requests to appear (up to 3 minutes)..."
  deadline=$(( $(date +%s) + 180 ))
  while [ -z "$(cert_requests_pending)" ] && [ "$(date +%s)" -lt "$deadline" ]; do sleep 10; done

  PENDING_CERTS="$(cert_requests_pending)"
  if [ -z "$PENDING_CERTS" ]; then
    warn "No certificate requests appeared. If the realm was already approved earlier, that is fine; otherwise check $STATE_DIR/backend-enroll.log."
  else
    echo
    echo "============================================================"
    echo "ACTION NEEDED: approve these certificate requests"
    echo
    echo "  1. Open the admin console:  $CONSOLE_URL"
    echo "  2. Sign in with the admin account you linked, and open Change Requests."
    echo "  3. Approve each request below:"
    while read -r id type; do
      [ -n "$id" ] && echo "       - $(describe_cert_request "$type")  [$id]"
    done <<<"$PENDING_CERTS"
    echo
    echo "Until these are approved, the app cannot save or open notes."
    echo "This script waits for you (up to 30 minutes)."
    echo "============================================================"
    echo

    deadline=$(( $(date +%s) + 1800 ))
    while [ -n "$(cert_requests_pending)" ]; do
      [ "$(date +%s)" -lt "$deadline" ] || die "Certificate requests are still not approved. Approve them, then run scripts/init.sh again."
      sleep 15
    done
    echo "  approved. Giving the backend about 90 seconds to collect its certificates..."
    sleep 90
  fi

  kill "$BACKEND_PID" 2>/dev/null
  trap - EXIT
  stage_mark certs-approved
fi

echo
echo "Done. Realm '$REALM' is set up on hosted TideCloak: $TIDECLOAK_URL"
echo "Next:"
echo "  1. Start the app:  ./scripts/run.sh   then open $APP_ORIGIN and log in as the admin you linked."
echo "  2. Your first save adds the lock policy. If the app says the policy is awaiting approval, approve its"
echo "     Change Request in the admin console ($CONSOLE_URL), then save again."
