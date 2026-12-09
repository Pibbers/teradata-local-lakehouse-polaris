-- =============================================================
-- 05_otf_setup.sql
-- Configure OTF (Open Table Format) DATALAKE access to the
-- Iceberg table registered in Apache Polaris (REST catalog).
--
-- DATALAKE objects live in TD_SERVER_DB.
-- EXTERNAL SECURITY DEFINER TRUSTED resolves auth objects from
-- the DATALAKE's owner database — which is always TD_SERVER_DB.
-- Auth objects MUST be created in TD_SERVER_DB, NOT in the
-- session user's home database.
--
-- Contrast with FOREIGN TABLE (NOS in 01/02): those auth objects
-- live in lakehouse_demo because DEFINER TRUSTED resolves from
-- the foreign table's owner database.
--
-- Table reference after setup: lakehouse_iceberg.demo.sales_events
--
-- ─── IMPORTANT — LOCAL SILO (S3-COMPATIBLE) CONSTRAINT ────────────────────
-- rest_catalog_type('polaris') requires a cloud storage backend:
--   AWS S3     → supported (Teradata DB 20.00.27.x / v27+)
--   Azure ADLS → supported (v29+)
--   GCS        → supported (v29+)
--   Silo / on-prem S3-compatible → NOT supported via standard DDL
--     (ref: Teradata OTF REST Catalog Phase 2 availability matrix,
--      Feature #11: N/A — "Managed catalog by Teradata only")
--
-- This script is production-correct for AWS S3 deployments.
-- For local Silo + Teradata OTF, use rest_catalog_type('gravitino')
-- instead — Gravitino supports on-prem S3-compatible storage (v27+).
-- =============================================================

-- Suppress "object not found" on DROP DATALAKE so re-runs are safe
.SET ERRORLEVEL 3807 SEVERITY 0

-- Auth objects for DATALAKE must be in TD_SERVER_DB
DATABASE TD_SERVER_DB;

-- Polaris OAuth2 service principal credentials.
-- USER = POLARIS_SERVICE_CLIENT_ID, PASSWORD = POLARIS_SERVICE_CLIENT_SECRET
-- (from .env — set by polaris-setup bootstrap)
-- NOTE: polaris-setup pins the principal's credentials to the .env values
-- (via the Polaris credential-reset API), so the values below just need to
-- match POLARIS_SERVICE_CLIENT_ID / POLARIS_SERVICE_CLIENT_SECRET in .env.
REPLACE AUTHORIZATION polaris_catalog_auth
  AS DEFINER TRUSTED
  USER     '8f944c70d19e4a46'
  PASSWORD '6b415573b2343a66f1a2b569c3982ec3';

-- Silo / S3 storage credentials
REPLACE AUTHORIZATION minio_storage_auth
  AS DEFINER TRUSTED
  USER     'minioadmin'
  PASSWORD 'minioadmin';

-- Switch back to user database before DROP/CREATE DATALAKE
DATABASE lakehouse_demo;

DROP DATALAKE lakehouse_iceberg;

-- Restore normal error handling after the DROP
.SET ERRORLEVEL 3807 SEVERITY 8

-- Create the DATALAKE using the Polaris REST catalog.
-- Replace <HOST_IP> with the value of HOST_IP from .env
-- (the Docker host IP reachable from Teradata).
--
-- catalog_location  : Polaris REST API endpoint
-- idp_location      : Polaris OAuth2 token endpoint
-- catalog_headers   : passes the Polaris realm name
-- storage_location  : Iceberg warehouse root in S3/Silo
-- storage_region    : any value satisfies the AWS SDK; irrelevant for Silo
--
-- NOTE: storage_location must be an s3:// URI pointing to an AWS S3 bucket
-- when using Polaris with Teradata OTF. Silo is not supported at this time.
CREATE DATALAKE lakehouse_iceberg
  EXTERNAL SECURITY DEFINER TRUSTED CATALOG polaris_catalog_auth,
  EXTERNAL SECURITY DEFINER TRUSTED STORAGE minio_storage_auth
USING
  CATALOG_TYPE      ('rest')
  REST_CATALOG_TYPE ('polaris')
  CATALOG_LOCATION  ('http://192.168.1.242:8181/api/catalog/')
  CATALOG_NAME      ('lakehouse_catalog')
  CATALOG_HEADERS   ('{"Polaris-Realm":"default-realm"}')
  IDP_TYPE          ('custom')
  IDP_LOCATION      ('http://192.168.1.242:8181/api/catalog/v1/oauth/tokens')
  IDP_TOKEN_SCOPE   ('PRINCIPAL_ROLE:ALL')
  STORAGE_LOCATION  ('s3://iceberg/warehouse/')
  STORAGE_REGION    ('us-east-1')
TABLE FORMAT iceberg;

-- Verify: lists Polaris namespaces visible in the catalog.
-- 'demo' appears after create_iceberg.py has run successfully.
HELP DATALAKE lakehouse_iceberg;
