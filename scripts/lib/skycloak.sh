#!/usr/bin/env bash
# Helpers for scripts/init.sh: Skycloak public API, TideCloak admin API, change requests.
# Sourced, not executed. Secrets stay in shell variables and scripts/.state/ (gitignored).

SKY_API="https://api.skycloak.io"
SKY_APP="https://app.skycloak.io"
SKY_LOGIN="https://login.app.skycloak.io/realms/skycloak/protocol/openid-connect"
SKY_VER="2026-06-01.beta"
TIDE_VERSION_FLOOR="0.14.46"   # lowest TideCloak version whose setUpTideRealm licenses (measured)

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }

# Split "BODY\nCODE" output into globals. Keeps bodies with newlines intact.
_split() { SPLIT_CODE="${1##*$'\n'}"; SPLIT_BODY="${1%$'\n'*}"; }

# --- Skycloak public API (API-Key header only; Bearer never works here) -----------------------
sky() { # sky METHOD PATH [curl args] -> SKY_CODE, SKY_BODY
  local method="$1" path="$2"; shift 2
  local out
  out="$(curl -s -m 60 -X "$method" "$SKY_API$path" -H "API-Key: $SKYCLOAK_API_KEY" \
         -H "API-Version: $SKY_VER" -w '\n%{http_code}' "$@")" || out=$'\n000'
  _split "$out"; SKY_CODE="$SPLIT_CODE"; SKY_BODY="$SPLIT_BODY"
}

device_login() { # OAuth device flow, public client skycloak-mcp (no secret). Sets DEVICE_TOKEN.
  local dev device_code interval tok err deadline
  dev="$(curl -s -X POST "$SKY_LOGIN/auth/device" -d client_id=skycloak-mcp -d scope=openid)"
  device_code="$(jq -r '.device_code // empty' <<<"$dev")"
  [ -n "$device_code" ] || die "Skycloak device login did not start: $dev"
  interval="$(jq -r '.interval // 5' <<<"$dev")"
  echo
  echo "Approve this login in your browser (code: $(jq -r '.user_code' <<<"$dev")):"
  echo "  $(jq -r '.verification_uri_complete' <<<"$dev")"
  echo "Waiting (the code expires in 10 minutes)..."
  deadline=$(( $(date +%s) + 600 ))
  while :; do
    sleep "$interval"
    [ "$(date +%s)" -lt "$deadline" ] || die "device code expired. Run scripts/init.sh again."
    tok="$(curl -s -X POST "$SKY_LOGIN/token" \
      -d grant_type=urn:ietf:params:oauth:grant-type:device_code \
      -d "device_code=$device_code" -d client_id=skycloak-mcp)"
    err="$(jq -r '.error // empty' <<<"$tok")"
    case "$err" in
      "")                    DEVICE_TOKEN="$(jq -r '.access_token' <<<"$tok")"; export DEVICE_TOKEN; return 0 ;;
      authorization_pending) : ;;
      slow_down)             interval=$((interval + 5)) ;;
      *)                     die "Skycloak device login failed: $err" ;;
    esac
  done
}

ensure_api_key() { # reuse the stored key if the API accepts it, otherwise mint one
  local keyfile="$STATE_DIR/skycloak-api-key" minted code
  if [ -s "$keyfile" ]; then
    SKYCLOAK_API_KEY="$(cat "$keyfile")"; export SKYCLOAK_API_KEY
    sky GET /clusters
    case "$SKY_CODE" in
      200)     say "Reusing the stored Skycloak API key"; return 0 ;;
      401|403) echo "Stored Skycloak key was rejected (HTTP $SKY_CODE). Minting a new one." ;;
      *)       die "Cannot reach the Skycloak API (HTTP $SKY_CODE). Not minting a key; check your connection." ;;
    esac
  fi
  say "Signing in to Skycloak"
  device_login
  minted="$(curl -s -m 60 -X POST "$SKY_APP/api/cli/keys" \
    -H "Authorization: Bearer $DEVICE_TOKEN" -H "Content-Type: application/json" \
    -d '{"name":"notes-app-init","scopes":["clusters:write","realms:write","applications:write","realm-users:write","identity-providers:write","clusters:credentials:read","clusters:logs:read","clusters:events:read"]}' \
    -w '\n%{http_code}')"
  _split "$minted"; code="$SPLIT_CODE"
  [ "$code" = 201 ] || [ "$code" = 200 ] || die "Minting a Skycloak API key failed (HTTP $code): $SPLIT_BODY"
  SKYCLOAK_API_KEY="$(jq -r '.full_key' <<<"$SPLIT_BODY")"; export SKYCLOAK_API_KEY
  [ -n "$SKYCLOAK_API_KEY" ] && [ "$SKYCLOAK_API_KEY" != null ] || die "Skycloak returned no full_key"
  ( umask 077; printf '%s' "$SKYCLOAK_API_KEY" > "$keyfile" )   # shown once by Skycloak: store it
  say "Stored the new API key in $keyfile (gitignored)"
}

latest_version() { # newest TideCloak version Skycloak will provision, at or above the floor
  sky GET /cluster-types/tidecloak/versions
  [ "$SKY_CODE" = 200 ] || die "Could not read the TideCloak version list (HTTP $SKY_CODE): $SKY_BODY"
  local newest
  newest="$(jq -r '(if type=="array" then . elif type=="object" then (.versions // .data // []) else [] end)
                   | .[] | (if type=="string" then . else (.version // empty) end)' <<<"$SKY_BODY" \
            | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' | sort -V | tail -1)"
  [ -n "$newest" ] || die "Skycloak listed no TideCloak versions: $SKY_BODY"
  if [ "$(printf '%s\n%s\n' "$TIDE_VERSION_FLOOR" "$newest" | sort -V | head -1)" != "$TIDE_VERSION_FLOOR" ]; then
    die "Newest Skycloak TideCloak is $newest, below the $TIDE_VERSION_FLOOR floor. Ask Skycloak to add a newer version."
  fi
  printf '%s' "$newest"
}

create_cluster() { # create_cluster NAME VERSION -> CLUSTER_ID (reuses a stored one)
  local name="$1" version="$2"
  if [ -s "$STATE_DIR/cluster-id" ]; then
    CLUSTER_ID="$(cat "$STATE_DIR/cluster-id")"
    say "Reusing cluster $CLUSTER_ID from an earlier run"
    return 0
  fi
  say "Creating a hosted TideCloak cluster $name on version $version (this takes a few minutes)"
  sky POST /clusters -H "Content-Type: application/json" \
    -d "$(jq -n --arg n "$name" --arg v "$version" '{type:"tidecloak",name:$n,size:"small",location:"us",version:$v}')"
  case "$SKY_CODE" in 200|201) : ;; *) die "Creating the cluster failed (HTTP $SKY_CODE): $SKY_BODY" ;; esac
  [ "$(jq -r '.type' <<<"$SKY_BODY")" = tidecloak ] || die "Skycloak did not create a TideCloak cluster (type=$(jq -r '.type' <<<"$SKY_BODY")). Check the workspace has TideCloak enabled."
  [ "$(jq -r '.version' <<<"$SKY_BODY")" = "$version" ] || die "Skycloak changed the requested version. Refusing to continue on an unexpected build."
  CLUSTER_ID="$(jq -r '.id' <<<"$SKY_BODY")"
  printf '%s' "$CLUSTER_ID" > "$STATE_DIR/cluster-id"
}

wait_available() {
  local i status
  for i in $(seq 1 60); do
    sky GET "/clusters/$CLUSTER_ID"
    status="$(jq -r '.status // empty' <<<"$SKY_BODY")"
    echo "  cluster status: ${status:-unknown} ($i)"
    case "$status" in
      available) return 0 ;;
      failed)    die "Cluster provisioning failed. Check its logs in the Skycloak dashboard." ;;
    esac
    sleep 15
  done
  die "Cluster did not become available in time. Run scripts/init.sh again to resume."
}

load_cluster_credentials() { # the per-cluster automation client, used for all admin calls
  sky GET "/clusters/$CLUSTER_ID/credentials"
  [ "$SKY_CODE" = 200 ] || die "Could not read cluster credentials (HTTP $SKY_CODE)"
  ( umask 077; printf '%s' "$SKY_BODY" > "$STATE_DIR/cluster-credentials.json" )
  SKY_CLIENT_ID="$(jq -r '.client_id' <<<"$SKY_BODY")"
  SKY_CLIENT_SECRET="$(jq -r '.client_secret' <<<"$SKY_BODY")"
  SKY_TOKEN_URL="$(jq -r '.token_url' <<<"$SKY_BODY")"
  TIDECLOAK_URL="https://${CLUSTER_ID}.us.skycloak.io"
  export SKY_CLIENT_ID SKY_CLIENT_SECRET SKY_TOKEN_URL TIDECLOAK_URL
}

# --- TideCloak admin API (fresh token per call: admin tokens are short-lived) ---------------
tc_token() {
  curl -s -X POST "$SKY_TOKEN_URL" \
    --data-urlencode grant_type=client_credentials \
    --data-urlencode "client_id=$SKY_CLIENT_ID" \
    --data-urlencode "client_secret=$SKY_CLIENT_SECRET" | jq -r '.access_token'
}

tc() { # tc METHOD PATH [curl args] -> TC_CODE, TC_BODY
  local method="$1" path="$2"; shift 2
  local out
  out="$(curl -s -m 120 -X "$method" "$TIDECLOAK_URL$path" \
         -H "Authorization: Bearer $(tc_token)" -w '\n%{http_code}' "$@")" || out=$'\n000'
  _split "$out"; TC_CODE="$SPLIT_CODE"; TC_BODY="$SPLIT_BODY"
}

# A governed write (IGA on) answers 202 with a change request instead of applying. Accepting it here
# is correct; approve_all_pending then commits it.
gov_ok() { case "$1" in 200|201|202|204) return 0 ;; *) return 1 ;; esac; }

# Change requests that are still PENDING and are not ones we ignore. Prints "id actionType" lines.
pending_crs() {
  tc GET "/admin/realms/$REALM/iga/change-requests?status=PENDING"
  jq -r 'if type=="array" then .[] | select(.actionType | IN("DISABLE_IGA","DELETE_REALM","OFFBOARD_REALM") | not)
         | "\(.id) \(.actionType)" else empty end' <<<"$TC_BODY" 2>/dev/null
}

# Authorize and commit every pending change request, then VERIFY none are left. A leftover change
# request means a later step would run against a realm that does not have the change. Stop instead.
approve_all_pending() {
  local id pass left
  while read -r id _; do
    [ -n "$id" ] || continue
    tc POST "/admin/realms/$REALM/iga/change-requests/$id/authorize" -H "Content-Type: application/json" -d '{}'
  done < <(pending_crs)
  for pass in 1 2 3 4 5; do
    tc GET "/admin/realms/$REALM/iga/change-requests?status=PENDING"
    local ready
    ready="$(jq -r 'if type=="array" then .[] | select(.actionType | IN("DISABLE_IGA","DELETE_REALM","OFFBOARD_REALM") | not)
                    | select(.readyToCommit==true) | .id else empty end' <<<"$TC_BODY" 2>/dev/null)"
    [ -z "$ready" ] && break
    for id in $ready; do
      tc POST "/admin/realms/$REALM/iga/change-requests/$id/commit"
    done
    sleep 2
  done
  left="$(pending_crs)"
  if [ -n "$left" ]; then
    echo "$left" >&2
    die "Change requests above are still pending and cannot be committed by script. Approve them in the admin console ($TIDECLOAK_URL/realms/$REALM/tide-console/), then run scripts/init.sh again."
  fi
}

# A governed write can be refused with 409 PENDING_CHANGE_REQUEST_CONFLICT while another change request
# on the same entity is still pending (left over from an earlier run that stopped before approving it).
# gov_write METHOD PATH [curl args]: sends the write. On that conflict it authorizes and commits the
# blocking change request and sends the write again. One role grant can create one change request per
# role, so several blockers can come in a row; it gives up after 10 rounds.
gov_write() {
  local round cr
  tc "$@"
  for round in $(seq 1 10); do
    [ "$TC_CODE" = 409 ] && [[ "$TC_BODY" == *PENDING_CHANGE_REQUEST_CONFLICT* ]] || return 0
    cr="$(jq -r '.conflictingChangeRequestId // empty' <<<"$TC_BODY" 2>/dev/null)"
    [ -n "$cr" ] || return 0
    warn "Change request $cr blocks this write. Authorizing and committing it first."
    tc POST "/admin/realms/$REALM/iga/change-requests/$cr/authorize" -H "Content-Type: application/json" -d '{}'
    tc POST "/admin/realms/$REALM/iga/change-requests/$cr/commit"
    tc "$@"
  done
}

# --- Stage markers and realm resolution -----------------------------------------------------
# Markers are per realm, so a new realm always starts from its own stages.
stage_done() { [ -f "$STATE_DIR/$REALM.$1" ]; }
stage_mark() { : > "$STATE_DIR/$REALM.$1"; }

# The realm this deployment uses. Recorded once, so re-runs use the same realm.
resolve_realm() { # resolve_realm BASE_NAME -> realm name on stdout
  if [ -s "$STATE_DIR/realm-name" ]; then cat "$STATE_DIR/realm-name"; else printf '%s' "$1"; fi
}
record_realm() { printf '%s' "$1" > "$STATE_DIR/realm-name"; }

realm_exists() { # realm_exists NAME -> 0 if the realm is on the cluster
  tc GET "/admin/realms/$1"
  [ "$TC_CODE" = 200 ]
}

# A fresh realm name for a half-set-up one: notes -> notes-2 -> notes-3 ... Never reuses a name that exists.
next_free_realm() {
  local base="$1" n=2 candidate
  while :; do
    candidate="$base-$n"
    realm_exists "$candidate" || { printf '%s' "$candidate"; return 0; }
    n=$((n + 1))
    [ "$n" -le 20 ] || die "No free realm name near '$base'. Delete old test realms in the admin console."
  done
}
