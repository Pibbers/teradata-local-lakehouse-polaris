#!/usr/bin/env bash
# =============================================================
# reset_demo.sh
# Wipe all demo data and Teradata objects so run_demo.sh can
# be re-run against a clean state.
#
# What this drops:
#   Teradata  — all tables, foreign tables, auth objects
#               (in lakehouse_demo AND TD_SERVER_DB), the
#               DATALAKE, and the lakehouse_demo database
#   Silo      — all buckets; recreates raw + iceberg empty
#   Polaris   — drops every table in the demo namespace (incl. the
#               ones Teradata created), then drops and re-creates
#               the namespace so all registrations are gone
# =============================================================

set -euo pipefail
cd "$(dirname "$0")"

# ── Load .env ─────────────────────────────────────────────────
if [[ -f .env ]]; then
  set -a; source .env; set +a
fi

HOST_IP="${HOST_IP:-192.168.1.242}"
TD_HOST="${TD_HOST:-192.168.1.159}"
TD_USER="${TD_USER:-dbc}"
TD_PASSWORD="${TD_PASSWORD:-dbc}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:-minioadmin}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:-minioadmin}"
MINIO_API_PORT="${MINIO_API_PORT:-9000}"
POLARIS_PORT="${POLARIS_PORT:-8181}"
POLARIS_ROOT_CLIENT_ID="${POLARIS_ROOT_CLIENT_ID:-root}"
POLARIS_ROOT_CLIENT_SECRET="${POLARIS_ROOT_CLIENT_SECRET:-s3cr3t}"
POLARIS_SERVICE_CLIENT_ID="${POLARIS_SERVICE_CLIENT_ID:-pyiceberg_service}"
POLARIS_SERVICE_CLIENT_SECRET="${POLARIS_SERVICE_CLIENT_SECRET:-pyiceberg_secret}"
POLARIS_CATALOG_NAME="${POLARIS_CATALOG_NAME:-lakehouse_catalog}"

BOLD="\033[1m"; RED="\033[31m"; GREEN="\033[32m"; YELLOW="\033[33m"; RESET="\033[0m"
ok()   { echo -e "${GREEN}  ✓  $*${RESET}"; }
skip() { echo -e "${YELLOW}  -  $*${RESET}"; }
fail() { echo -e "${RED}  ✗  $*${RESET}"; }   # reports but keeps resetting
info() { echo -e "${YELLOW}  →  $*${RESET}"; }
hr()   { echo -e "\n${BOLD}═══════════════════════════════════════${RESET}"; }

# ── BTEQ helper: run SQL, ignore object-not-found errors ──────
drop_td() {
  local desc="$1"
  local sql="$2"
  local bteq_output
  bteq_output=$(
    {
      printf ".SET WIDTH 200;\n"
      printf ".SET ERRORLEVEL 3807 SEVERITY 0;\n"
      printf ".SET ERRORLEVEL 5495 SEVERITY 0;\n"
      printf ".LOGON %s/%s,%s;\n" "$TD_HOST" "$TD_USER" "$TD_PASSWORD"
      printf "%s\n" "$sql"
      printf "\n.LOGOFF;\n.EXIT;\n"
    } | docker compose exec -T tpt bteq 2>&1
  ) || true

  # Match BTEQ's "*** Failure|Error <code>" lines only: BTEQ echoes the
  # ".SET ERRORLEVEL 3807 ..." commands above, so bare "3807" or "Error"
  # patterns matched every drop (known-issues #5).
  if echo "$bteq_output" | grep -qiE "\*\*\* (Failure|Error) (3802|3807|5495)\b|does not exist"; then
    skip "$desc — not found, skipping"
  elif echo "$bteq_output" | grep -qE "\*\*\* (Failure|Error) [0-9]+"; then
    echo -e "${RED}  ✗  $desc — unexpected error:${RESET}"
    echo "$bteq_output" | grep -E "\*\*\* (Failure|Error) [0-9]+" | head -3
  else
    ok "$desc"
  fi
}

# ── 1. Teradata objects ───────────────────────────────────────
hr
echo -e "${BOLD}1/3  Drop Teradata objects${RESET}"

tpt_status=$(docker compose ps tpt --format "{{.Status}}" 2>/dev/null || echo "missing")
if ! echo "$tpt_status" | grep -qi "running\|up"; then
  info "Starting tpt container..."
  docker compose up -d tpt
  sleep 3
fi

# Drop tables and foreign tables first (they depend on auth objects)
drop_td "DROP TABLE sales_events_nos_out_verify"  "DROP TABLE lakehouse_demo.sales_events_nos_out_verify;"
drop_td "DROP TABLE sales_events_nos_out"         "DROP TABLE lakehouse_demo.sales_events_nos_out;"
drop_td "DROP TABLE sales_events_td"              "DROP TABLE lakehouse_demo.sales_events_td;"
drop_td "DROP TABLE sales_events_nos"             "DROP TABLE lakehouse_demo.sales_events_nos;"

# Drop the DATALAKE (OTF) — Teradata stores it in TD_SERVER_DB internally
drop_td "DROP DATALAKE lakehouse_iceberg"         "DROP DATALAKE lakehouse_iceberg;"

# Drop auth objects in lakehouse_demo (NOS auth)
drop_td "DROP AUTHORIZATION minio_nos_auth"       "DROP AUTHORIZATION lakehouse_demo.minio_nos_auth;"
drop_td "DROP AUTHORIZATION minio_write_auth"     "DROP AUTHORIZATION lakehouse_demo.minio_write_auth;"

# Drop all DALAKEs in TD_SERVER_DB (must precede auth object drops)
info "Dropping all demo DALAKEs in TD_SERVER_DB..."
datalake_names=$(
  {
    printf ".SET WIDTH 200;\n"
    printf ".SET ERRORLEVEL SEVERITY 0;\n"
    printf ".LOGON %s/%s,%s;\n" "$TD_HOST" "$TD_USER" "$TD_PASSWORD"
    printf "SELECT TableName FROM DBC.Tables WHERE DatabaseName = 'TD_SERVER_DB' AND TableKind = 'K';\n"
    printf ".LOGOFF;\n.EXIT;\n"
  } | docker compose exec -T tpt bteq 2>&1 \
    | awk '/^[[:space:]]+[A-Za-z]/ && !/TableName/ && !/-------/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }' \
  || true
)
for dl in $datalake_names; do
  drop_td "DROP DATALAKE $dl" "DROP DATALAKE $dl;"
done

# Drop all auth objects in TD_SERVER_DB (OTF/DATALAKE auth)
info "Dropping all auth objects in TD_SERVER_DB..."
auth_names=$(
  {
    printf ".SET WIDTH 200;\n"
    printf ".LOGON %s/%s,%s;\n" "$TD_HOST" "$TD_USER" "$TD_PASSWORD"
    printf "SELECT AuthorizationName FROM DBC.Authorizations WHERE DatabaseName = 'TD_SERVER_DB';\n"
    printf ".LOGOFF;\n.EXIT;\n"
  } | docker compose exec -T tpt bteq 2>&1 \
    | awk '/^[[:space:]]+[A-Za-z]/ && !/Authorization/ && !/-------/ { gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print }' \
  || true
)
for auth in $auth_names; do
  drop_td "DROP AUTHORIZATION $auth (TD_SERVER_DB)" "DATABASE TD_SERVER_DB; DROP AUTHORIZATION $auth;"
done

# Drop the user database last
drop_td "DROP DATABASE lakehouse_demo"            "DROP DATABASE lakehouse_demo;"

# ── 2. Silo — wipe all buckets, recreate standard ones ───────
hr
echo -e "${BOLD}2/3  Reset Silo object store${RESET}"

# The Silo image bundles the mc client, so run it inside the running
# silo container rather than pulling a separate client image.
mc_cmd() {
  docker compose exec -T silo sh -c \
    "mc alias set local http://127.0.0.1:9000 '$MINIO_ROOT_USER' '$MINIO_ROOT_PASSWORD' --quiet >/dev/null && $1"
}

info "Listing existing Silo buckets..."
existing_buckets=$(mc_cmd "mc ls local/ --json 2>/dev/null" | python3 -c "
import sys, json
for line in sys.stdin:
    line = line.strip()
    if line:
        try:
            obj = json.loads(line)
            print(obj.get('key','').rstrip('/'))
        except Exception:
            pass
" 2>/dev/null || echo "")

for bucket in $existing_buckets; do
  [[ -z "$bucket" ]] && continue
  info "Removing bucket: $bucket"
  mc_cmd "mc rb --force local/$bucket 2>/dev/null || true" \
    && ok "Removed: $bucket" || skip "Could not remove: $bucket"
done

info "Creating bucket: raw"
mc_cmd "mc mb local/raw && mc anonymous set download local/raw" \
  && ok "Created: raw" || skip "raw already exists"

info "Creating bucket: iceberg"
mc_cmd "mc mb local/iceberg && mc anonymous set download local/iceberg" \
  && ok "Created: iceberg" || skip "iceberg already exists"

# ── 3. Polaris — reset namespace via REST API ─────────────────
hr
echo -e "${BOLD}3/3  Reset Apache Polaris catalog${RESET}"

polaris_status=$(docker compose ps polaris --format "{{.Status}}" 2>/dev/null || echo "missing")
if ! echo "$polaris_status" | grep -qi "healthy\|running"; then
  skip "Polaris not running — catalog reset skipped"
else
  info "Obtaining Polaris root token..."
  # Runs on the Docker host itself — use localhost rather than HOST_IP, which
  # is the address remote systems (Teradata) use and may not hairpin back to
  # this host (e.g. WSL2), even though the service is reachable externally.
  TOKEN_RESP=$(curl -sf --max-time 5 -X POST \
    "http://localhost:$POLARIS_PORT/api/catalog/v1/oauth/tokens" \
    -H "Polaris-Realm: default-realm" \
    -d "grant_type=client_credentials&client_id=${POLARIS_ROOT_CLIENT_ID}&client_secret=${POLARIS_ROOT_CLIENT_SECRET}&scope=PRINCIPAL_ROLE:ALL" \
    2>/dev/null || echo "")

  ROOT_TOKEN=$(echo "$TOKEN_RESP" | sed 's/.*"access_token":"\([^"]*\)".*/\1/')
  if [[ -z "$ROOT_TOKEN" || "$ROOT_TOKEN" == "$TOKEN_RESP" ]]; then
    skip "Could not obtain Polaris root token — catalog reset skipped"
  else
    # Obtain service token to delete namespace tables (respects catalog permissions)
    SVC_TOKEN_RESP=$(curl -s -X POST \
      "http://localhost:$POLARIS_PORT/api/catalog/v1/oauth/tokens" \
      -H "Polaris-Realm: default-realm" \
      -d "grant_type=client_credentials&client_id=${POLARIS_SERVICE_CLIENT_ID}&client_secret=${POLARIS_SERVICE_CLIENT_SECRET}&scope=PRINCIPAL_ROLE:ALL" \
      2>/dev/null || echo "")
    SVC_TOKEN=$(echo "$SVC_TOKEN_RESP" | sed 's/.*"access_token":"\([^"]*\)".*/\1/')

    AUTH_HEADER="Authorization: Bearer ${SVC_TOKEN:-$ROOT_TOKEN}"

    # Drop every table in the namespace: demo.sales_events (PyIceberg) and
    # demo.sales_daily_summary (created by Teradata in 07), plus anything
    # else left behind. Polaris refuses to drop a non-empty namespace.
    #
    # A purge drop makes Polaris read the table's metadata.json first — but
    # step 2 has already wiped the buckets, so it fails with 400 "Location
    # does not exist" and leaves a stale entry that breaks the next
    # create_iceberg.py run. Fall back to a plain drop, which only removes
    # the catalog entry (the files are already gone).
    NS_URL="http://localhost:$POLARIS_PORT/api/catalog/v1/${POLARIS_CATALOG_NAME}/namespaces/demo"
    table_names=$(curl -s --max-time 10 "${NS_URL}/tables" -H "$AUTH_HEADER" 2>/dev/null \
      | python3 -c "
import sys, json
try:
    for ident in json.load(sys.stdin).get('identifiers', []):
        print(ident['name'])
except Exception:
    pass
" 2>/dev/null || echo "")

    if [[ -z "$table_names" ]]; then
      skip "No Iceberg tables in namespace demo"
    fi
    for tbl in $table_names; do
      info "Dropping Iceberg table: demo.$tbl"
      TABLE_URL="${NS_URL}/tables/${tbl}"
      HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
        "${TABLE_URL}?purgeRequested=true" -H "$AUTH_HEADER" 2>/dev/null || echo "000")
      case "$HTTP_CODE" in
        2*|404) : ;;
        *) HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
             "$TABLE_URL" -H "$AUTH_HEADER" 2>/dev/null || echo "000") ;;
      esac
      case "$HTTP_CODE" in
        2*)  ok "Dropped table: demo.$tbl" ;;
        404) skip "Table demo.$tbl not found" ;;
        *)   fail "Table drop returned $HTTP_CODE for demo.$tbl — a stale entry will break the next run" ;;
      esac
    done

    # Drop namespace
    info "Dropping namespace: demo"
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X DELETE \
      "http://localhost:$POLARIS_PORT/api/catalog/v1/${POLARIS_CATALOG_NAME}/namespaces/demo" \
      -H "$AUTH_HEADER" 2>/dev/null || echo "000")
    case "$HTTP_CODE" in
      2*)  ok "Dropped namespace: demo" ;;
      404) skip "Namespace demo not found" ;;
      *)   skip "Namespace drop returned $HTTP_CODE" ;;
    esac

    # Recreate namespace
    info "Recreating namespace: demo"
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
      "http://localhost:$POLARIS_PORT/api/catalog/v1/${POLARIS_CATALOG_NAME}/namespaces" \
      -H "$AUTH_HEADER" \
      -H "Content-Type: application/json" \
      -d '{"namespace": ["demo"], "properties": {}}' 2>/dev/null || echo "000")
    case "$HTTP_CODE" in
      2*)  ok "Namespace demo recreated" ;;
      409) ok "Namespace demo already exists" ;;
      *)   skip "Namespace create returned $HTTP_CODE" ;;
    esac
  fi
fi

# ── Done ──────────────────────────────────────────────────────
hr
echo -e "${BOLD}Reset complete.${RESET}"
echo "Run ./run_demo.sh to rebuild from scratch."
