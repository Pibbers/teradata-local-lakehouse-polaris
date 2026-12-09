# Teradata Local Lakehouse with Apache Polaris

A Docker Compose-based development environment for building a local data lakehouse using Teradata, Apache Polaris (Iceberg REST catalog), and Silo (S3-compatible object storage).

## Overview

This project provides a containerized lakehouse foundation that integrates:
- **Teradata Database** — External relational database (configured via `.env`)
- **Silo** — S3-compatible object storage for data lake files
- **Apache Polaris** — Iceberg REST catalog for cataloging data lake tables, backed by PostgreSQL
- **TTU (Teradata Tools & Utilities)** — Tools and scripts for efficient data movement between systems including Teradata Parallel Transporter (TPT) and Teradata BTEQ

It demonstrates two ways Teradata can access data stored in object storage:
- **NOS (Native Object Storage)** — direct foreign-table reads/writes of raw Parquet files, no catalog involved.
- **OTF (Open Table Format)** — reading an Iceberg table registered in Polaris via a `DATALAKE` object, including snapshot history and time travel.

## Prerequisites

- **Docker & Docker Compose** — [Install Docker](https://docs.docker.com/get-docker/)
- **Python 3.9+** with pip — for the data generation and Iceberg setup scripts
- **Teradata Database** — Running externally (on-premises, cloud, or VM)
- **Host Machine IP** — Accessible from the Teradata system (for NOS foreign tables and OTF)


## Running the Demo

See [docs/demo-walkthrough.md](docs/demo-walkthrough.md) for a full explanation of each demo step, what objects are created, and what to look for in the output.

```bash
./run_demo.sh    # run the full demo end-to-end
./reset_demo.sh  # tear down and re-run cleanly
```

## Teradata Express setup

If you are using [**Teradata Express (TDExpress v20)**](https://downloads.teradata.com/download/database/teradata-express/vmware) as the Teradata instance, additional one-time configuration is required to enable Open Table Format (OTF) support for Demos 05–06.

See [docs/setup-td-express-20.md](docs/setup-td-express-20.md) for the full configuration guide, including:

- OTF feature flags (`JavaOTFFlags`, `NativeOTFFlags`, `DisableMOTF`, `ColumnarPurchased`)
- NOS / object storage flags (HTTP mode, path-style S3 addressing)
- Optimizer and pipeline performance flags
- Step-by-step `dbscontrol` commands and validation queries

## Quick Start

### 1. Clone & Configure

```bash
# Copy environment template
cp .env.example .env

# Edit with your settings
nano .env  # or your preferred editor
```

### 2. Set Required Variables in `.env`

```env
# Docker host IP (reachable from Teradata — find with: ip addr show | grep '192.168')
HOST_IP=<your-docker-host-ip>

# Teradata credentials (external database)
TD_HOST=<your-teradata-host>
TD_USER=<your-username>
TD_PASSWORD=<your-password>
TD_DATABASE=lakehouse_demo

# Silo credentials (optional, defaults provided)
MINIO_ROOT_USER=minioadmin
MINIO_ROOT_PASSWORD=minioadmin

# Apache Polaris (required)
POLARIS_ROOT_CLIENT_SECRET=<your-root-secret>
POLARIS_SERVICE_CLIENT_SECRET=<your-service-secret>

# PostgreSQL for Polaris metadata backend (required)
POLARIS_DB_PASSWORD=<your-db-password>
```

**Note:** See `.env.example` for all available configuration options.

### 3. Install Python Dependencies

```bash
pip install -r requirements.txt
```

### 4. Start Services

Start Silo only:
```bash
docker compose up -d silo silo-init
```

Start all services (Silo, Polaris, PostgreSQL, TPT):
```bash
docker compose up -d
```

Bootstrap the Polaris catalog (catalog, service principal, roles, `demo` namespace) — runs automatically the first time `run_demo.sh` is invoked, or manually:
```bash
docker compose run --rm polaris-setup
```

Verify services are running:
```bash
docker compose ps
```

Stop all services:
```bash
docker compose down
```

## Service Details

### Silo (S3-Compatible Object Store)

**Purpose:** Provides S3-compatible storage for lakehouse data files.

- **Image:** [`pgsty/silo`](https://github.com/pgsty/silo), a maintained, API-compatible fork of MinIO (the upstream `minio/minio` open-source image is no longer published). Pinned to a release tag; override with `SILO_IMAGE_TAG`. Silo keeps MinIO's `MINIO_*` environment variables, `/minio/*` routes and web console, so the variable names below are unchanged. The `mc` client is bundled in the image (`docker compose exec silo mc ...`).

- **API Endpoint:** `http://localhost:9000` (or configured `MINIO_API_PORT`)
- **Console UI:** `http://localhost:9001` (or configured `MINIO_CONSOLE_PORT`)
- **Default Credentials:** minioadmin / minioadmin
- **Storage Location:** Docker volume `silo-data:/data`
- **Buckets:** `raw` (NOS Parquet files), `iceberg` (Iceberg warehouse)

### Apache Polaris

**Purpose:** Iceberg REST catalog — catalogs all Iceberg tables and namespaces for the OTF path.

- **REST Catalog API:** `http://localhost:8181/api/catalog`
- **Management API / health check:** `http://localhost:8182` (`/q/health`)
- **Backend:** PostgreSQL (`polaris` schema, service `polaris-db`)
- **Root principal:** bootstrapped from `POLARIS_ROOT_CLIENT_ID` / `POLARIS_ROOT_CLIENT_SECRET`
- **Service principal:** created by `polaris-setup`; used by `create_iceberg.py` and Teradata's `DATALAKE` object. Some Polaris versions ignore the requested `clientId`/`clientSecret` and issue their own — `polaris-setup` detects this and prints the actual issued credentials, which must then be reflected in `.env` and `sql/teradata/05_otf_setup.sql`.

### PostgreSQL (Polaris Backend)

**Purpose:** Stores Polaris catalog metadata so it survives container restarts.

- **Service Name:** `polaris-db`
- **Default Credentials:** `polaris` / configured password
- **Database:** `polaris`

### TTU (Teradata Tools & Utilities)

**Purpose:** Provides the `bteq` binary used to run all Teradata SQL scripts. Started automatically by `run_demo.sh`.

- **Image:** `teradata/tpt:latest`
- **Volumes:** `./tpt/tbuild`, `./tpt/scripts`, `./data` (mounted into container)
- **Note:** Requires `accept_license: "Y"` environment variable

## Architecture

![Architecture Diagram](docs/Local-Lakehouse-Docker.png)

> **Note:** This diagram predates the Hive Metastore → Apache Polaris migration and may still depict Hive/MySQL. Treat the Service Details and Project Structure sections above/below as the source of truth until it's redrawn.

## Project Structure

```
.
├── README.md                    # This file
├── docker-compose.yml           # Docker services definition
├── .env.example                 # Environment variables template
├── .env                         # Local configuration (git-ignored)
├── requirements.txt             # Python dependencies
├── run_demo.sh                  # End-to-end demo runner
├── reset_demo.sh                # Tear down and reset for re-run
├── docker/
│   └── polaris-setup/           # One-shot Polaris bootstrap script
│       └── setup.sh
├── docs/
│   ├── demo-walkthrough.md      # Step-by-step demo explanation
│   └── setup-td-express-20.md  # TDExpress OTF configuration guide
├── scripts/
│   ├── generate_data.py         # Generates Parquet data → Silo
│   └── create_iceberg.py        # Creates Iceberg table in Apache Polaris
├── sql/teradata/                # BTEQ scripts (run in order by run_demo.sh)
│   ├── 00_setup_database.sql
│   ├── 01_nos_authorization.sql
│   ├── 02_nos_foreign_table.sql
│   ├── 03_nos_read_validation.sql
│   ├── 04_nos_writeback.sql
│   ├── 05_otf_setup.sql
│   └── 06_otf_read_validation.sql
├── data/                        # Local data staging (mounted into TPT container)
└── tpt/                         # TPT scripts and build artefacts (mounted into TPT container)
```

## Common Tasks

### View Silo Console

```bash
open http://localhost:9001
# Or navigate to http://<your-host>:9001
```

### Check Service Logs

```bash
# All services
docker compose logs -f

# Specific service
docker compose logs -f silo
docker compose logs -f polaris
docker compose logs -f polaris-db
```

### Check Polaris Health

```bash
curl -sf http://localhost:8182/q/health
```

### Re-run Polaris Bootstrap

```bash
docker compose run --rm polaris-setup
```

### Stop Individual Service

```bash
docker compose stop silo
```

### Reset the Demo

Drop all Teradata objects, Silo data, and the Polaris `demo` namespace so the demo can be re-run cleanly:

```bash
./reset_demo.sh
```

### Full Environment Teardown

Remove all containers and volumes (deletes all Silo and Polaris/PostgreSQL data):

```bash
docker compose down -v
docker compose up -d
```

## Networking

- **Network Name:** `demo-net` (bridge)
- **Services communicate** internally by hostname (e.g., `polaris`, `silo`, `polaris-db`)
- **External access** via localhost and configured ports
- **Teradata connectivity** uses `HOST_IP` environment variable for NOS foreign tables and OTF

## Logging

- Default logging driver: `json-file`
- Max log size: 10MB per file
- Max log files: 3 per service

## Troubleshooting

### Silo health check fails
```bash
# Check Silo container logs
docker compose logs silo

# Restart Silo
docker compose restart silo
```

### Cannot connect to Teradata
- Verify `TD_HOST`, `TD_USER`, `TD_PASSWORD` in `.env`
- Ensure Teradata system can reach `HOST_IP` on your Docker host
- Check firewall rules between systems

### Polaris health check fails / `polaris-setup` errors
- Verify PostgreSQL is running: `docker compose ps polaris-db`
- Check Polaris logs: `docker compose logs polaris`
- Check bootstrap logs: `docker compose logs polaris-setup`
- Restart Polaris: `docker compose restart polaris`

### OTF queries fail with authentication errors
- Polaris does not always honor the `POLARIS_SERVICE_CLIENT_ID`/`SECRET` requested at principal creation — it may issue its own instead.
- Re-run `docker compose run --rm polaris-setup` and check its final output for the actual issued credentials.
- Update `POLARIS_SERVICE_CLIENT_ID`/`SECRET` in `.env` **and** the literal `USER`/`PASSWORD` in `sql/teradata/05_otf_setup.sql` to match.

## Known Limitations

- **OTF write-back is not supported** on TD 20.00.28.81 — `INSERT INTO` an Iceberg table via `DATALAKE` triggers a database engine bug. Use NOS write-back (`WRITE_NOS`) instead.
- The Silo host/port are hardcoded in several SQL scripts (`02_nos_foreign_table.sql`, `04_nos_writeback.sql`, `05_otf_setup.sql`) because `WITH OVERRIDE LOCATION ENDPOINT` isn't supported on this TD version — update them if `HOST_IP` changes.
- The time-travel query in `06_otf_read_validation.sql` uses a hardcoded snapshot timestamp that must be updated after any `create_iceberg.py` re-run.

See [docs/demo-walkthrough.md](docs/demo-walkthrough.md#known-limitations) for full details.

For open investigations from the most recent test pass — including a WSL2
networking issue currently blocking NOS/OTF end-to-end validation on some
dev machines — see [docs/known-issues.md](docs/known-issues.md).

## Environment Variables Reference

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `HOST_IP` | ✓ | — | Docker host IP (reachable from Teradata) |
| `TD_HOST` | ✓ | — | Teradata database hostname/IP |
| `TD_USER` | ✓ | — | Teradata username |
| `TD_PASSWORD` | ✓ | — | Teradata password |
| `TD_DATABASE` | — | lakehouse_demo | Teradata database name |
| `MINIO_ROOT_USER` | — | minioadmin | Silo admin username |
| `MINIO_ROOT_PASSWORD` | — | minioadmin | Silo admin password |
| `MINIO_API_PORT` | — | 9000 | Silo API port |
| `MINIO_CONSOLE_PORT` | — | 9001 | Silo console port |
| `SILO_IMAGE_TAG` | — | RELEASE.2026-12-07T07-00-00Z | `pgsty/silo` image tag |
| `POLARIS_ROOT_CLIENT_ID` | — | root | Polaris root admin principal client ID |
| `POLARIS_ROOT_CLIENT_SECRET` | ✓ | — | Polaris root admin principal client secret |
| `POLARIS_CATALOG_NAME` | — | lakehouse_catalog | Polaris catalog name |
| `POLARIS_SERVICE_CLIENT_ID` | — | pyiceberg_service | Service principal client ID (used by scripts + Teradata) |
| `POLARIS_SERVICE_CLIENT_SECRET` | ✓ | — | Service principal client secret |
| `POLARIS_DB_USER` | — | polaris | Polaris Postgres backend username |
| `POLARIS_DB_PASSWORD` | ✓ | — | Polaris Postgres backend password |

## License

[Add your license information here]

## Support

For issues or questions, refer to the Docker Compose logs or consult the Teradata and Apache Polaris documentation.
