#!/bin/sh
# =============================================================
# Polaris one-shot bootstrap
#
# Runs once at stack startup to configure the Polaris catalog:
#   1. Obtain a root OAuth2 token
#   2. Create the Iceberg catalog (points to MinIO)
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
SVC_CLIENT_ID="${POLARIS_SERVICE_CLIENT_ID:-pyiceberg_service}"
SVC_CLIENT_SECRET="${POLARIS_SERVICE_CLIENT_SECRET:-pyiceberg_secret}"
MINIO_BUCKET="${MINIO_WAREHOUSE_BUCKET:-iceberg}"
MINIO_EXT="${MINIO_EXTERNAL_ENDPOINT:-http://localhost:9000}"
MINIO_INT="${MINIO_INTERNAL_ENDPOINT:-http://minio-server:9000}"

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
    \"allowedLocations\": [\"s3://${MINIO_BUCKET}/\"],
    \"endpoint\": \"${MINIO_EXT}\",
    \"endpointInternal\": \"${MINIO_INT}\",
    \"pathStyleAccess\": true
  },
  \"properties\": {
    \"default-base-location\": \"s3://${MINIO_BUCKET}/warehouse/\"
  }
}"
ok "Catalog: ${CATALOG}"

# ── 3. Create service principal ──────────────────────────────
info "Creating service principal: ${SVC_CLIENT_ID}"
# Pass clientSecret so Polaris uses the pre-defined value (supported in Polaris ≥1.0).
# If Polaris ignores the clientSecret and generates its own, the service principal
# credentials check at step 7 will print a warning and you must update .env manually.
mgmt_post "/principals" "{
  \"principal\": {\"name\": \"${SVC_CLIENT_ID}\", \"type\": \"SERVICE\"},
  \"credentials\": {\"clientId\": \"${SVC_CLIENT_ID}\", \"clientSecret\": \"${SVC_CLIENT_SECRET}\"}
}"
ok "Principal: ${SVC_CLIENT_ID}"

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

info "Assigning service_role → ${SVC_CLIENT_ID}"
mgmt_put "/principals/${SVC_CLIENT_ID}/principal-roles" \
  '{"principalRole": {"name": "service_role"}}'
ok "Roles assigned"

# ── 8. Create 'demo' namespace (verifies service credentials) ─
info "Verifying service principal token and creating namespace: demo"
SVC_TOKEN_RESP=$(curl -s -X POST \
  "${POLARIS_HOST}/api/catalog/v1/oauth/tokens" \
  -H "Polaris-Realm: default-realm" \
  -d "grant_type=client_credentials&client_id=${SVC_CLIENT_ID}&client_secret=${SVC_CLIENT_SECRET}&scope=PRINCIPAL_ROLE:ALL")

SVC_TOKEN=$(echo "$SVC_TOKEN_RESP" | sed 's/.*"access_token":"\([^"]*\)".*/\1/')

if [ -z "$SVC_TOKEN" ] || [ "$SVC_TOKEN" = "$SVC_TOKEN_RESP" ]; then
  warn "Could not authenticate as ${SVC_CLIENT_ID}."
  warn "Polaris may have generated a different secret than '${SVC_CLIENT_SECRET}'."
  warn "Check docker logs polaris-setup and update POLARIS_SERVICE_CLIENT_SECRET in .env."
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
printf "    Principal : %s\n" "${SVC_CLIENT_ID}"
printf "    Namespace : demo\n"
