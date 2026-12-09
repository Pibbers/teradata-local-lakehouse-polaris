# Teradata Local Lakehouse with Apache Polaris

A Docker Compose environment that stands up a local data lakehouse next to an external Teradata system, using **Apache Polaris** as the Iceberg REST catalog and **Silo** as S3-compatible object storage.

It demonstrates two ways Teradata can work with data in object storage:

- **NOS (Native Object Storage)** — foreign-table reads of raw Parquet files, and write-back with `WRITE_NOS`. No catalog involved.
- **OTF (Open Table Format)** — reading **and writing** Iceberg tables registered in Polaris through a Teradata `DATALAKE` object: snapshot history, time travel, `CREATE TABLE` / `INSERT` / `UPDATE` / `DELETE`, and a PyIceberg read-back of what Teradata wrote.

**Last verified:** full `./reset_demo.sh && ./run_demo.sh` pass on 2026-12-09, including the OTF write-back (Demo 07), against Teradata (TDExpress) **20.00.31.x**, `apache/polaris:latest` and `pgsty/silo` `RELEASE.2026-12-07T07-00-00Z`. 

## Architecture

![Architecture diagram](docs/Local-Lakehouse-Polaris-Docker.jpeg)

Two address spaces matter:

- **`localhost`**: the host scripts (`run_demo.sh`, `reset_demo.sh`, `scripts/*.py`) run on the Docker host and talk to Silo/Polaris via `localhost`.
- **`HOST_IP`**: Teradata runs elsewhere on the network and reaches Silo and Polaris through the Docker host's LAN IP. Teradata needs inbound access to **9000** (Silo) and **8181** (Polaris).

> `docs/Local-Lakehouse-Docker.png` is the original diagram from the Hive Metastore/MinIO version of this project and is no longer accurate.

## Prerequisites

- **Docker & Docker Compose** — [Install Docker](https://docs.docker.com/get-docker/)
- **Python 3.9+** with pip, plus `curl` and `nc` on the host (used by `run_demo.sh`)
- **Teradata Database 20.x with OTF enabled**, running externally (a TDExpress VM). For TDExpress, see [Teradata Express setup](#teradata-express-setup).
- **Network path from Teradata to the Docker host** on TCP 9000 and 8181. On a Windows/WSL2 host this needs extra firewall configuration — see [Docker host on Windows / WSL2](#docker-host-on-windows--wsl2).

## Quick Start

### 1. Configure `.env`

```bash
cp .env.example .env
nano .env   # or your preferred editor
```

```env
# Docker host IP reachable from Teradata (find with: ip addr show | grep '192.168')
HOST_IP=<your-docker-host-ip>

# Teradata (external)
TD_HOST=<your-teradata-host>
TD_USER=<your-username>
TD_PASSWORD=<your-password>

# Silo (defaults shown)
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=minioadmin

# Apache Polaris
POLARIS_ROOT_CLIENT_SECRET=<your-root-secret>
POLARIS_SERVICE_CLIENT_ID=<service-client-id>
POLARIS_SERVICE_CLIENT_SECRET=<your-service-secret>
POLARIS_DB_PASSWORD=<your-db-password>
```

See [Environment Variables Reference](#environment-variables-reference) for everything else.

### 2. Make the Teradata SQL match `.env`

The BTEQ scripts in `sql/teradata/` are plain SQL with **literal values**: Teradata 20.x doesn't support `WITH OVERRIDE LOCATION ENDPOINT`, and the scripts aren't templated. Before the first run, and whenever `HOST_IP` or a credential changes, update:

| Value | Where it appears |
|---|---|
| `HOST_IP` | `02_nos_foreign_table.sql` (`LOCATION`), `04_nos_writeback.sql` (2 × `LOCATION`), `05_otf_setup.sql` (`CATALOG_LOCATION`, `IDP_LOCATION`, `STORAGE_ENDPOINT`) |
| Silo user/password | `01_nos_authorization.sql`, `04_nos_writeback.sql`, `05_otf_setup.sql` (`minio_storage_auth`) |
| `POLARIS_SERVICE_CLIENT_ID` / `SECRET` | `05_otf_setup.sql` (`polaris_catalog_auth` `USER` / `PASSWORD`) |
| `POLARIS_CATALOG_NAME` | `05_otf_setup.sql` (`CATALOG_NAME`) |

```bash
grep -nE "192\.168|minioadmin|USER  |PASSWORD '|CATALOG_NAME" sql/teradata/*.sql
```

### 3. Install Python dependencies

```bash
python3 -m venv .venv && source .venv/bin/activate   # optional
pip install -r requirements.txt
```

### 4. Start services

```bash
docker compose up -d
docker compose ps
```

`docker compose up -d` starts Silo, creates the `raw` and `iceberg` buckets (`silo-init`), starts PostgreSQL, creates the Polaris schema and root principal in it (`polaris-bootstrap`), starts Polaris, then runs `polaris-setup` once to bootstrap the catalog. `run_demo.sh` also runs `polaris-setup` if it hasn't completed yet.

### 5. Run the demo

```bash
./run_demo.sh    # full demo end-to-end
./reset_demo.sh  # drop everything the demo created, so it can be re-run cleanly
```

[docs/demo-walkthrough.md](docs/demo-walkthrough.md) explains each stage, the objects it creates and the expected output.

## Teradata Express setup

On [**Teradata Express (TDExpress v20)**](https://downloads.teradata.com/download/database/teradata-express/vmware), OTF needs one-time configuration before Demos 05–07 will work. Demo 07 (OTF writes) also needs `JavaOTFFlags = 0` and `DisableMOTF = FALSE`.

To check whether a node is already configured, copy `scripts/validate-otf-setup.sh` to the TDExpress node and run it there as root. It checks the Columnar licence flag, the 9 `TD_OTFDB` functions and the OTF feature flags. Exit code `0` means ready, `1` means setup is needed and `2` means the checks couldn't run.

[docs/setup-td-express-20.md](docs/setup-td-express-20.md) has the full guide:

- OTF feature flags (`JavaOTFFlags`, `NativeOTFFlags`, `DisableMOTF`, `ColumnarPurchased`)
- NOS / object storage flags (HTTP mode, path-style S3 addressing)
- Optimizer and pipeline performance flags
- `dbscontrol` commands, validation queries and diagnostics

## Service Details

### Silo (S3-compatible object store)

- **Image:** [`pgsty/silo`](https://github.com/pgsty/silo), a maintained, API-compatible fork of MinIO. The upstream `minio/minio` open-source image is no longer published. The tag is pinned; override it with `SILO_IMAGE_TAG`. Silo keeps MinIO's `MINIO_*` environment variables, `/minio/*` routes and web console, and bundles the `mc` client (`docker compose exec silo mc ...`).
- **API:** `http://localhost:9000` (`MINIO_API_PORT`)
- **Console:** `http://localhost:9001` (`MINIO_CONSOLE_PORT`)
- **Credentials:** `minioadmin` / `minioadmin` by default
- **Storage:** Docker volume `silo-data`
- **Buckets:** `raw` (NOS Parquet files) and `iceberg` (Iceberg warehouse, `s3://iceberg/warehouse/`), created by `silo-init`

### Apache Polaris

- **Image:** `apache/polaris:1.4.0` (pinned; `polaris-bootstrap` uses `apache/polaris-admin-tool` at the same version, so change both tags together)
- **REST catalog API:** `http://localhost:8181/api/catalog` (OAuth2 token endpoint: `/api/catalog/v1/oauth/tokens`, realm `default-realm`)
- **Management API / health:** `http://localhost:8182` (`/q/health`)
- **Backend:** PostgreSQL (`polaris-db`) via `POLARIS_PERSISTENCE_TYPE=relational-jdbc`. Catalog state survives restarts.
- **Root principal:** created by the `polaris-bootstrap` one-shot service from `POLARIS_ROOT_CLIENT_ID` / `POLARIS_ROOT_CLIENT_SECRET`. It runs on every `up` but only acts on an empty database, so changing these values later requires removing the `polaris-db-data-18` volume.

### polaris-setup (one-shot bootstrap)

`docker/polaris-setup/setup.sh` runs in a `curlimages/curl` container. It's idempotent, so it's safe to re-run with `docker compose run --rm polaris-setup`. It:

1. Creates the catalog `POLARIS_CATALOG_NAME` with S3 storage at `s3://iceberg/warehouse/`. The external endpoint is `http://HOST_IP:9000`, the internal endpoint is `http://silo:9000`, and path-style access is on.
2. Creates the service principal `pyiceberg_service`, then **resets its credentials to `POLARIS_SERVICE_CLIENT_ID` / `SECRET` from `.env`** on every run. Polaris ignores the credentials supplied at creation time, so `.env` stays authoritative through this reset.
3. Creates the `service_role` principal role and the `catalog_admin` catalog role, grants `CATALOG_MANAGE_CONTENT`, and wires the roles to the principal.
4. Authenticates as the service principal and creates the `demo` namespace.

The service principal is used by both `create_iceberg.py` and Teradata's `DATALAKE` object.

> The catalog's storage endpoint is fixed when the catalog is created. If `HOST_IP` changes later, the catalog keeps the old value. See [docs/known-issues.md](docs/known-issues.md).

### PostgreSQL (Polaris backend)

- **Service:** `polaris-db` (`postgres:18`), volume `polaris-db-data-18` mounted at `/var/lib/postgresql` (PostgreSQL 18+ images keep data in `/var/lib/postgresql/18/docker`)
- **Database / user:** `polaris` / `POLARIS_DB_USER` (default `polaris`)
- **Upgrading from an older checkout:** earlier versions used `postgres:15` with volume `polaris-db-data`, and Polaris kept its catalog in memory, so that volume holds no catalog data. Run `./reset_demo.sh` and `./run_demo.sh` to rebuild the catalog, then remove the old volume with `docker volume rm td-local-lakehouse-polaris_polaris-db-data`.

### tpt (Teradata Tools & Utilities)

Provides the `bteq` binary that `run_demo.sh` and `reset_demo.sh` use to run SQL against `TD_HOST`. Both scripts start the container if it isn't running.

- **Image:** `teradata/tpt:latest` (requires `accept_license: "Y"`)
- **Volumes:** `./tpt/tbuild`, `./tpt/scripts`, `./data`

## Project Structure

```
.
├── README.md
├── docker-compose.yml           # Silo, silo-init, polaris-db, polaris-bootstrap, polaris, polaris-setup, tpt
├── .env.example                 # Environment template (copy to .env, git-ignored)
├── requirements.txt             # Python deps for the host scripts
├── run_demo.sh                  # End-to-end demo runner
├── reset_demo.sh                # Drop all demo objects/data for a clean re-run
├── docker/
│   └── polaris-setup/setup.sh   # One-shot Polaris bootstrap
├── docs/
│   ├── demo-walkthrough.md      # Stage-by-stage demo explanation
│   ├── setup-td-express-20.md   # TDExpress OTF configuration guide
│   └── Local-Lakehouse-Docker.png  # Legacy (Hive/MinIO-era) diagram
├── scripts/
│   ├── generate_data.py         # Raw Parquet → s3://raw/sales_events/ (NOS)
│   ├── create_iceberg.py        # Iceberg table demo.sales_events via Polaris (OTF)
│   ├── iceberg_catalog.py       # Shared PyIceberg connection to Polaris + Silo
│   ├── verify_iceberg_writes.py # PyIceberg read-back of Teradata's Iceberg writes (07)
│   └── validate-otf-setup.sh    # Run ON the TDExpress node: is OTF configured?
└── sql/teradata/                # BTEQ scripts, run in order by run_demo.sh
    ├── 00_setup_database.sql
    ├── 01_nos_authorization.sql
    ├── 02_nos_foreign_table.sql
    ├── 03_nos_read_validation.sql
    ├── 04_nos_writeback.sql
    ├── 05_otf_setup.sql
    ├── 06_otf_read_validation.sql
    └── 07_otf_writeback.sql
```

`data/` and `tpt/` are created on demand as bind mounts for the tpt container.

## Common Tasks

```bash
# Logs
docker compose logs -f polaris          # or silo, polaris-db, polaris-bootstrap, polaris-setup

# Health
curl -sf http://localhost:8182/q/health               # Polaris
curl -sf http://localhost:9000/minio/health/live      # Silo

# Re-run the Polaris bootstrap (also re-pins service principal credentials)
docker compose run --rm polaris-setup

# Browse buckets
open http://localhost:9001     # Silo console

# Re-check Teradata's Iceberg writes from PyIceberg (after 07)
python3 scripts/verify_iceberg_writes.py

# Reset demo state (Teradata objects, Silo buckets, Polaris demo namespace)
./reset_demo.sh

# Full teardown: removes containers AND volumes (all Silo + Polaris data)
docker compose down -v
docker compose up -d
```

**Check that Teradata can reach the Docker host.** Run this from the Teradata node:

```bash
curl -s -o /dev/null -w "%{http_code}\n" http://<HOST_IP>:9000/minio/health/live   # expect 200
curl -s -o /dev/null -w "%{http_code}\n" http://<HOST_IP>:8181/api/catalog/v1/config # expect 401
```

`run_demo.sh` checks only that the host can reach Silo, Polaris and Teradata. It doesn't test the Teradata → `HOST_IP` path, so a failure there first shows up as a hang or timeout in BTEQ.

## Docker host on Windows / WSL2

If Docker runs under WSL2, Teradata on the LAN can't reach the containers by default. The setup that works (verified 2026-12-09):

1. **Mirrored networking** (Windows 11 22H2+): put this in `%UserProfile%\.wslconfig`, then run `wsl --shutdown` from Windows (not from inside WSL):
   ```ini
   [wsl2]
   networkingMode=mirrored
   ```
   `HOST_IP` is then the Windows host's LAN IP.
2. **Inbound firewall rules**, from an *elevated* PowerShell. You need both a Windows Defender rule and a Hyper-V firewall rule, because WSL's mirrored-mode Hyper-V firewall blocks inbound traffic by default:
   ```powershell
   New-NetFirewallRule -DisplayName "Lakehouse 9000-9001 LAN" -Direction Inbound -Protocol TCP -LocalPort 9000,9001 -Action Allow -Profile Any
   New-NetFirewallRule -DisplayName "Polaris 8181-8182 LAN"   -Direction Inbound -Protocol TCP -LocalPort 8181,8182 -Action Allow -Profile Any
   New-NetFirewallHyperVRule -Name "WSL-Lakehouse-In" -DisplayName "WSL lakehouse ports" -Direction Inbound `
     -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' -Protocol TCP -LocalPorts 8181,8182,9000,9001 -Action Allow
   ```
   The `VMCreatorId` is WSL's. Confirm it with `Get-NetFirewallHyperVVMSetting`.

DHCP can change the Windows host's LAN IP. When it does, update `HOST_IP`, the SQL scripts (Quick Start step 2), and the Polaris catalog endpoint (see known issues). History: [docs/known-issues.md](docs/known-issues.md) items 1–2.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| BTEQ hangs on `CREATE FOREIGN TABLE` (step 02) | Teradata can't reach `HOST_IP:9000` | Check with `curl` from the Teradata node; open the firewall (see [WSL2](#docker-host-on-windows--wsl2)) |
| `Error 7825 ... ICEBERG_IMPORT ... Connect to http://<HOST_IP>:8181 failed: Connection timed out` (step 05) | Port 8181 blocked between Teradata and the host | Open 8181 inbound |
| `create_iceberg.py` fails with `401` / `unauthorized_client` | Service principal credentials don't match `.env` | `docker compose run --rm polaris-setup` (re-pins them) |
| OTF query fails with `Error 6321 OTF Error ... Service: S3, Status Code: 403` | `DATALAKE` is missing `STORAGE_ENDPOINT`, so Teradata sends reads to real AWS S3 | Keep `STORAGE_ENDPOINT`, `S3_PATH_STYLE_ACCESS('true')` and `S3_SSL_ENABLED('false')` in `05_otf_setup.sql` |
| Filtered OTF query fails with `Error 4952 ... Error while decompressing AVRO data` | Iceberg manifests written with PyIceberg's deflate codec | `create_iceberg.py` sets `write.avro.compression-codec=null`; rebuild the table |
| `create_iceberg.py` fails with `400` in `table_exists` after a reset | Stale table entry left in Polaris | Fixed in `reset_demo.sh` (falls back to a non-purge drop); re-run `./reset_demo.sh` |
| `Error 6301` on `SELECT` while `HELP DATALAKE` works | OTF functions/flags missing on Teradata | [setup-td-express-20.md](docs/setup-td-express-20.md) diagnostics, `validate-otf-setup.sh` |
| Time-travel query fails with `Failure 6302 ... Cannot find snapshot at or before ...` | A hand-written `AS OF TIMESTAMP` literal predates the table's snapshots (it's rebuilt every run) | Use a time from `TD_SNAPSHOTS()`; 06 generates its queries from it |
| `DROP TABLE` on an OTF table fails with `Failure 4893 ... requires the PURGE ALL or NO PURGE option` | OTF drops must say what happens to the files | `DROP TABLE dl.db.t PURGE ALL` (catalog entry + files) or `NO PURGE` (catalog entry only) |
| `FOR SNAPSHOT AS OF 123...` fails with `Failure 3707` | Snapshot IDs must be string literals | `FOR SNAPSHOT AS OF '123...'` |
| OTF `INSERT`/`UPDATE`/`DELETE` rejected or engine error (step 07) | MOTF disabled, Iceberg writes off, or TD older than 20.00.31.x | [setup-td-express-20.md](docs/setup-td-express-20.md) flags 732 and 282; upgrade |
| `verify_iceberg_writes.py` fails | Teradata's writes don't match the source data, or 07 didn't run | Re-run 07, then the script; it prints each mismatching row |
| Polaris unhealthy / `polaris-setup` errors | DB not up, `polaris-bootstrap` failed, or bad root secret | `docker compose ps -a polaris-db polaris-bootstrap`, `docker compose logs polaris-bootstrap polaris polaris-setup` |
| Cannot connect to Teradata | `TD_HOST` / credentials / firewall | Check `.env`; `nc -zv <TD_HOST> 1025` |

## Known Limitations

- **Literal values in SQL:** the Teradata scripts embed `HOST_IP`, Silo credentials and the Polaris service credentials (see [Quick Start step 2](#2-make-the-teradata-sql-match-env)).
- **OTF writes need TD 20.00.31.x or later.** On 20.00.28.81, `INSERT INTO` an Iceberg table triggered a database engine bug. `MERGE` isn't supported on OTF tables.
- **Run order matters for 06.** 07 appends a 2024-07-02 slot to `demo.sales_events`, so re-running 06 on its own after 07 shows 40,000 rows instead of 35,000. Time travel to the 5th snapshot still returns 25,000.
- **Polaris catalog storage endpoint is set once.** It's set from `HOST_IP` when the catalog is created and doesn't change afterwards; `polaris-setup` doesn't detect drift.
- **`TD_DATABASE` is informational:** the SQL scripts always use `lakehouse_demo`.

See [docs/known-issues.md](docs/known-issues.md) for details and history.

## Environment Variables Reference

| Variable | Required | Default | Used by |
|----------|----------|---------|---------|
| `HOST_IP` | ✓ | — | Docker host IP reachable from Teradata; Polaris catalog's external S3 endpoint. Must also be written into the SQL scripts. |
| `TD_HOST` | ✓ | — | Teradata hostname/IP (BTEQ logon, connectivity check) |
| `TD_USER` | ✓ | — | Teradata user (needs `CREATE DATABASE`, `DATALAKE` and `TD_SERVER_DB` authorization rights; `dbc` on TDExpress) |
| `TD_PASSWORD` | ✓ | — | Teradata password |
| `TD_DATABASE` | — | `lakehouse_demo` | Passed to the tpt container only; SQL uses `lakehouse_demo` |
| `MINIO_ROOT_USER` | — | `minioadmin` | Silo admin user (Silo keeps MinIO's variable names) |
| `MINIO_ROOT_PASSWORD` | — | `minioadmin` | Silo admin password |
| `MINIO_API_PORT` | — | `9000` | Silo S3 API port |
| `MINIO_CONSOLE_PORT` | — | `9001` | Silo console port |
| `SILO_IMAGE_TAG` | — | `RELEASE.2026-12-07T07-00-00Z` | `pgsty/silo` image tag |
| `POLARIS_ROOT_CLIENT_ID` | — | `root` | Polaris root principal client ID |
| `POLARIS_ROOT_CLIENT_SECRET` | ✓ | — | Polaris root principal secret (bootstrap, `reset_demo.sh`) |
| `POLARIS_CATALOG_NAME` | — | `lakehouse_catalog` | Polaris catalog name (also `CATALOG_NAME` in `05_otf_setup.sql`) |
| `POLARIS_SERVICE_CLIENT_ID` | — | `pyiceberg_service` | Service principal client ID; pinned by `polaris-setup`; used by `create_iceberg.py` and `05_otf_setup.sql` |
| `POLARIS_SERVICE_CLIENT_SECRET` | ✓ | — | Service principal secret (same consumers) |
| `POLARIS_DB_USER` | — | `polaris` | Polaris PostgreSQL user |
| `POLARIS_DB_PASSWORD` | ✓ | — | Polaris PostgreSQL password |

Polaris ports 8181/8182 are fixed in `docker-compose.yml`.

## License

[Add your license information here]
