#!/bin/sh
# =============================================================
# Polaris one-shot bootstrap
#
# Runs once at stack startup to configure the Polaris catalog:
#   1. Obtain a root OAuth2 token
#   2. Create the Iceberg catalog (points to Silo object storage)
#   3. Create a service principal with known credentials
#   4. Create principal role + catalog role
#   5. Grant CATALOG_MANAGE_CONTENT privilege
#   6. Wire roles to the principal
#   7. Create the 'demo' namespace
#
# Safe to re-run: 409 (already exists) responses are ignored.
# =============================================================
set -e

POLARIS_HOST="${POLARIS_HOST:-http://polaris:8181}"
ROOT_CLIENT_ID="${POLARIS_ROOT_CLIENT_ID:-root}"
ROOT_CLIENT_SECRET="${POLARIS_ROOT_CLIENT_SECRET:-s3cr3t}"
CATALOG="${POLARIS_CATALOG_NAME:-lakehouse_catalog}"
# PRINCIPAL_NAME is the stable identity used to look up/create the principal
# so re-runs stay idempotent. SVC_CLIENT_ID/SECRET are the OAuth credentials
# used to authenticate as it — Polaris may issue different ones than requested
# (see step 3), so these must NOT be conflated with the principal's name.
PRINCIPAL_NAME="pyiceberg_service"
SVC_CLIENT_ID="${POLARIS_SERVICE_CLIENT_ID:-pyiceberg_service}"
SVC_CLIENT_SECRET="${POLARIS_SERVICE_CLIENT_SECRET:-pyiceberg_secret}"
S3_BUCKET="${S3_WAREHOUSE_BUCKET:-iceberg}"
S3_EXT="${S3_EXTERNAL_ENDPOINT:-http://localhost:9000}"
S3_INT="${S3_INTERNAL_ENDPOINT:-http://silo:9000}"

ok()   { printf "  ✓  %s\n" "$*"; }
info() { printf "  →  %s\n" "$*"; }
warn() { printf "  !  %s\n" "$*"; }

# ── Helper: POST to management API, ignore 409 (already exists) ──
mgmt_post() {
  local path="$1"
  local body="$2"
  local http_code
  http_code=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    "${POLARIS_HOST}/api/management/v1${path}" \
    -H "Authorization: Bearer ${ROOT_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$body")
  case "$http_code" in
    2*)  : ;;           # success
    409) warn "already exists: ${path}" ;;
    *)   warn "unexpected ${http_code} for POST ${path}" ;;
  esac
}

# ── Helper: PUT to management API ────────────────────────────────
mgmt_put() {
  local path="$1"
  local body="$2"
  local http_code
  http_code=$(curl -s -o /dev/null -w "%{http_code}" -X PUT \
    "${POLARIS_HOST}/api/management/v1${path}" \
    -H "Authorization: Bearer ${ROOT_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "$body")
  case "$http_code" in
    2*)  : ;;
    409) warn "already assigned: ${path}" ;;
    *)   warn "unexpected ${http_code} for PUT ${path}" ;;
  esac
}

# ── 1. Root token ─────────────────────────────────────────────
info "Obtaining root OAuth2 token..."
TOKEN_RESP=$(curl -sf -X POST \
  "${POLARIS_HOST}/api/catalog/v1/oauth/tokens" \
  -H "Polaris-Realm: default-realm" \
  -d "grant_type=client_credentials&client_id=${ROOT_CLIENT_ID}&client_secret=${ROOT_CLIENT_SECRET}&scope=PRINCIPAL_ROLE:ALL")

ROOT_TOKEN=$(echo "$TOKEN_RESP" | sed 's/.*"access_token":"\([^"]*\)".*/\1/')
if [ -z "$ROOT_TOKEN" ] || [ "$ROOT_TOKEN" = "$TOKEN_RESP" ]; then
  printf "ERROR: failed to obtain root token.\nResponse: %s\n" "$TOKEN_RESP"
  exit 1
fi
ok "Root token obtained"

# ── 2. Create catalog ────────────────────────────────────────
info "Creating catalog: ${CATALOG}"
mgmt_post "/catalogs" "{
  \"name\": \"${CATALOG}\",
  \"type\": \"INTERNAL\",
  \"storageConfigInfo\": {
    \"storageType\": \"S3\",
    \"allowedLocations\": [\"s3://${S3_BUCKET}/\"],
    \"endpoint\": \"${S3_EXT}\",
    \"endpointInternal\": \"${S3_INT}\",
    \"pathStyleAccess\": true
  },
  \"properties\": {
    \"default-base-location\": \"s3://${S3_BUCKET}/warehouse/\"
  }
}"
ok "Catalog: ${CATALOG}"

# ── 3. Create service principal ──────────────────────────────
info "Creating service principal: ${PRINCIPAL_NAME}"
# Pass clientSecret so Polaris uses the pre-defined value where that's honored.
# Some Polaris versions ignore the supplied clientId/clientSecret and generate
# their own instead — parse whatever the response actually contains and use
# that for step 8, rather than assuming the configured value stuck.
PRINCIPAL_RESP=$(curl -s -X POST \
  "${POLARIS_HOST}/api/management/v1/principals" \
  -H "Authorization: Bearer ${ROOT_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "{
    \"principal\": {\"name\": \"${PRINCIPAL_NAME}\", \"type\": \"SERVICE\"},
    \"credentials\": {\"clientId\": \"${SVC_CLIENT_ID}\", \"clientSecret\": \"${SVC_CLIENT_SECRET}\"}
  }")

ACTUAL_CLIENT_ID=$(echo "$PRINCIPAL_RESP" | sed 's/.*"clientId":"\([^"]*\)".*/\1/')
ACTUAL_CLIENT_SECRET=$(echo "$PRINCIPAL_RESP" | sed 's/.*"clientSecret":"\([^"]*\)".*/\1/')
if [ -z "$ACTUAL_CLIENT_ID" ] || [ "$ACTUAL_CLIENT_ID" = "$PRINCIPAL_RESP" ]; then
  # Principal already existed (409) or response shape differed — fall back
  # to the configured credentials, which is correct if this is a re-run.
  ACTUAL_CLIENT_ID="${SVC_CLIENT_ID}"
  ACTUAL_CLIENT_SECRET="${SVC_CLIENT_SECRET}"
  info "Principal already exists"
fi

# Force the principal's credentials to the configured values. Polaris ignores
# the clientId/clientSecret supplied at creation and issues its own, and a
# principal persisted in polaris-db keeps whatever pair it was issued earlier —
# either way .env and 05_otf_setup.sql drift out of sync (known-issues #3).
# The reset endpoint accepts explicit credentials, so pin them on every run.
RESET_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
  "${POLARIS_HOST}/api/management/v1/principals/${PRINCIPAL_NAME}/reset" \
  -H "Authorization: Bearer ${ROOT_TOKEN}" \
  -H "Content-Type: application/json" \
  -d "{\"clientId\": \"${SVC_CLIENT_ID}\", \"clientSecret\": \"${SVC_CLIENT_SECRET}\"}")
case "$RESET_CODE" in
  2*)
    ACTUAL_CLIENT_ID="${SVC_CLIENT_ID}"
    ACTUAL_CLIENT_SECRET="${SVC_CLIENT_SECRET}"
    ok "Principal credentials pinned to configured clientId ${SVC_CLIENT_ID}" ;;
  *)
    warn "credential reset returned ${RESET_CODE} — falling back to issued/configured credentials" ;;
esac
ok "Principal: ${PRINCIPAL_NAME}"

# ── 4. Create principal role ─────────────────────────────────
info "Creating principal role: service_role"
mgmt_post "/principal-roles" '{"principalRole": {"name": "service_role"}}'
ok "Principal role: service_role"

# ── 5. Create catalog role ───────────────────────────────────
info "Creating catalog role: catalog_admin in ${CATALOG}"
mgmt_post "/catalogs/${CATALOG}/catalog-roles" '{"catalogRole": {"name": "catalog_admin"}}'
ok "Catalog role: catalog_admin"

# ── 6. Grant CATALOG_MANAGE_CONTENT ─────────────────────────
info "Granting CATALOG_MANAGE_CONTENT to catalog_admin"
mgmt_put "/catalogs/${CATALOG}/catalog-roles/catalog_admin/grants" \
  '{"grant": {"type": "catalog", "privilege": "CATALOG_MANAGE_CONTENT"}}'
ok "Privilege granted"

# ── 7. Assign catalog role → principal role → principal ──────
info "Assigning catalog_admin → service_role"
mgmt_put "/principal-roles/service_role/catalog-roles/${CATALOG}" \
  '{"catalogRole": {"name": "catalog_admin"}}'

info "Assigning service_role → ${PRINCIPAL_NAME}"
mgmt_put "/principals/${PRINCIPAL_NAME}/principal-roles" \
  '{"principalRole": {"name": "service_role"}}'
ok "Roles assigned"

# ── 8. Create 'demo' namespace (verifies service credentials) ─
info "Verifying service principal token and creating namespace: demo"
SVC_TOKEN_RESP=$(curl -s -X POST \
  "${POLARIS_HOST}/api/catalog/v1/oauth/tokens" \
  -H "Polaris-Realm: default-realm" \
  -d "grant_type=client_credentials&client_id=${ACTUAL_CLIENT_ID}&client_secret=${ACTUAL_CLIENT_SECRET}&scope=PRINCIPAL_ROLE:ALL")

SVC_TOKEN=$(echo "$SVC_TOKEN_RESP" | sed 's/.*"access_token":"\([^"]*\)".*/\1/')

if [ -z "$SVC_TOKEN" ] || [ "$SVC_TOKEN" = "$SVC_TOKEN_RESP" ]; then
  warn "Could not authenticate as ${PRINCIPAL_NAME} (clientId ${ACTUAL_CLIENT_ID})."
  warn "Check docker logs polaris-setup for details."
  warn "Skipping namespace creation — re-run after updating credentials."
else
  NS_CODE=$(curl -s -o /dev/null -w "%{http_code}" -X POST \
    "${POLARIS_HOST}/api/catalog/v1/${CATALOG}/namespaces" \
    -H "Authorization: Bearer ${SVC_TOKEN}" \
    -H "Content-Type: application/json" \
    -d '{"namespace": ["demo"], "properties": {}}')
  case "$NS_CODE" in
    2*)  ok "Namespace: demo" ;;
    409) ok "Namespace: demo (already exists)" ;;
    *)   warn "Namespace creation returned ${NS_CODE}" ;;
  esac
fi

printf "\n"
ok "Polaris bootstrap complete"
printf "    Catalog   : %s\n" "${CATALOG}"
printf "    REST API  : %s/api/catalog\n" "${POLARIS_HOST}"
printf "    Principal : %s (clientId: %s)\n" "${PRINCIPAL_NAME}" "${ACTUAL_CLIENT_ID}"
printf "    Namespace : demo\n"

if [ "$ACTUAL_CLIENT_ID" != "$SVC_CLIENT_ID" ]; then
  printf "\n"
  warn "Polaris issued its own clientId/clientSecret instead of the configured ones."
  warn "Update these in .env and in sql/teradata/05_otf_setup.sql (polaris_catalog_auth):"
  printf "    POLARIS_SERVICE_CLIENT_ID=%s\n"     "${ACTUAL_CLIENT_ID}"
  printf "    POLARIS_SERVICE_CLIENT_SECRET=%s\n" "${ACTUAL_CLIENT_SECRET}"
fi
