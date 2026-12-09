# Demo Walkthrough

This document explains each step of the end-to-end lakehouse demo, what it does, and what to look for in the output.

## Overview

The demo shows two ways Teradata can access data stored in object storage:

- **NOS (Native Object Store)** — Teradata reads raw Parquet files directly using a foreign table, and writes back using the `WRITE_NOS` table value function.
- **OTF (Open Table Format)** — Teradata reads an Iceberg table registered in Apache Polaris (REST catalog) via a `DATALAKE` object, including metadata inspection and time travel. It also **writes** Iceberg: it creates its own partitioned table, appends to the table PyIceberg created, and corrects data with `UPDATE`/`DELETE`. PyIceberg then reads the results back.

Running `./run_demo.sh` executes all seven stages in order. Each stage is described below.

**Last verified:** full reset-and-run on 2026-12-09 against Teradata 20.00.31.105. Row counts below come from that run. Timestamps and snapshot IDs change on every run.

---

## Running the Demo

```bash
# Ensure Docker services are up (also runs the polaris-setup bootstrap)
docker compose up -d

# Run the full demo
./run_demo.sh

# Reset all Teradata objects, Silo data and the Polaris demo namespace
./reset_demo.sh
```

Before the first run, make sure the literal values in `sql/teradata/*.sql` (`HOST_IP`, Silo and Polaris credentials) match `.env`. See the README's Quick Start step 2.

### What `reset_demo.sh` does

1. **Teradata:** drops the demo tables and foreign tables, the `lakehouse_iceberg` DATALAKE, the NOS auth objects in `lakehouse_demo`, **every** DATALAKE and authorization object in `TD_SERVER_DB`, and finally the `lakehouse_demo` database. Missing objects are skipped.
2. **Silo:** removes **every** bucket, then recreates empty `raw` and `iceberg` buckets.
3. **Polaris:** drops **every** table in the `demo` namespace (`sales_events` and the Teradata-created `sales_daily_summary`), then drops the `demo` namespace and recreates it. Each table drop tries `purgeRequested=true` first. That fails once the buckets are gone, so it falls back to a plain drop, which removes the catalog entry.

> Steps 1 and 2 are not scoped to this demo. They remove all DATALAKEs and auth objects in `TD_SERVER_DB`, and all Silo buckets.

---

## Stage 1 — Docker Service Health

`run_demo.sh` checks that the `silo` and `polaris` containers are healthy and that `polaris-setup` has exited successfully. If `polaris-setup` hasn't run yet, the script runs it. If the containers aren't running, start them with:

```bash
docker compose up -d silo polaris
docker compose run --rm polaris-setup
```

---

## Stage 2 — Connectivity Checks

The script runs on the Docker host and checks what the host itself can reach:

| Check | Purpose |
|---|---|
| `localhost:9000` (TCP + `/minio/health/live`) | Silo S3 API |
| `localhost:8182/q/health` reports `UP` | Polaris |
| `TD_HOST:1025` (TCP) | Teradata database |

The checks use `localhost` rather than `HOST_IP` on purpose: `HOST_IP` is the address *Teradata* uses to reach the host.

These checks do **not** prove that Teradata can reach `HOST_IP:9000` and `HOST_IP:8181`, and both NOS and OTF depend on that path. If it's blocked, step 02 hangs or step 05 fails with `Error 7825 ... Connection timed out`. To check it, run this from the Teradata node:

```bash
curl -s -o /dev/null -w "%{http_code}\n" http://<HOST_IP>:9000/minio/health/live    # 200
curl -s -o /dev/null -w "%{http_code}\n" http://<HOST_IP>:8181/api/catalog/v1/config  # 401 (reachable)
```

---

## Stage 3 — TPT Container

The Teradata Parallel Transporter (`tpt`) container provides the `bteq` binary used to run all SQL scripts. The demo starts it automatically if it is not already running.

---

## Stage 4 — Generate Raw Sample Data (NOS path)

**Script:** `scripts/generate_data.py`

Generates synthetic `sales_events` data and uploads it to Silo as Parquet files under the path `s3://raw/sales_events/`. Files are partitioned by date and hour:

```
raw/
└── sales_events/
    └── 2024/
        ├── 06/29/<hour>/  ← ~5,000 rows per file
        ├── 06/30/<hour>/
        └── ...            (7 files total, ~35,000 rows)
```

The `PATHPATTERN` on the NOS foreign table maps these folder levels to virtual columns (`dir2`=year, `dir3`=month, `dir4`=day, `var5`=hour) used for partition pruning in Demo 03.

---

## Stage 5 — Create Iceberg Table in Apache Polaris (OTF path)

**Script:** `scripts/create_iceberg.py`

Connects to Polaris as the service principal (`POLARIS_SERVICE_CLIENT_ID`/`SECRET`). It creates the `demo` namespace if needed, then drops and recreates the Iceberg table `demo.sales_events`. Data files go to Silo at `s3://iceberg/warehouse/demo/sales_events/`.

The table is unpartitioned, format-version 2, with Snappy Parquet data files. It gets 7 appends of 5,000 rows each, so it has **7 snapshots** and **35,000 rows**, covering the same 3 days as the NOS Parquet files from Stage 4.

Manifests are written **uncompressed** (`write.avro.compression-codec = null`). PyIceberg's deflate codec leaves trailing bytes after each Avro block. Teradata's reader rejects them, and filtered queries then fail with `Error 4952 ... Error while decompressing AVRO data`.

Because the table is recreated on every run, its snapshot IDs and timestamps change each time. Demo 06 looks them up at run time.

This table is accessed by Teradata through the `DATALAKE` object created in Demo 05.

---

## Stage 6 — Teradata SQL Scripts via BTEQ

All SQL scripts run inside the `tpt` container via BTEQ, connected to the external Teradata system.

### Demo 00 — Create Database

**File:** `sql/teradata/00_setup_database.sql`

Creates the `lakehouse_demo` database (from `dbc`) with 10 GB of permanent space. The NOS objects and the native table are created here.

```
Object created: lakehouse_demo (database)
```

---

### Demo 01 — NOS Authorization

**File:** `sql/teradata/01_nos_authorization.sql`

Creates a `DEFINER TRUSTED` authorization object (`minio_nos_auth`) in `lakehouse_demo` that holds the Silo credentials used by `CREATE FOREIGN TABLE` to authenticate NOS reads.

> **Note:** Teradata 20.x (tested on 20.00.28.81 and 20.00.31.105) doesn't support `WITH OVERRIDE LOCATION ENDPOINT`, so the Silo host and port are embedded directly in the `LOCATION` path (`/s3/<HOST_IP>:9000/raw/`) in Demos 02 and 04.

```
Object created: lakehouse_demo.minio_nos_auth
```

---

### Demo 02 — NOS Foreign Table

**File:** `sql/teradata/02_nos_foreign_table.sql`

Creates a foreign table `sales_events_nos` that points directly at the raw Parquet files in Silo. No data is copied — queries run against the files in place.

The `PATHPATTERN` clause exposes folder levels as virtual columns:

| Virtual column | Path level | Example value |
|---|---|---|
| `dir2` | Year | `2024` (SMALLINT) |
| `dir3` | Month | `'06'` (VARCHAR) |
| `dir4` | Day | `'29'` (VARCHAR) |
| `var5` | Hour | `'08'` (VARCHAR) |

These columns do not appear in the `CREATE FOREIGN TABLE` column list — they are injected by the NOS engine and visible via `HELP TABLE`.

```
Object created: lakehouse_demo.sales_events_nos
```

---

### Demo 03 — NOS Read Validation

**File:** `sql/teradata/03_nos_read_validation.sql`

Validates that NOS reads work correctly and loads data into a native Teradata table. Runs five queries in sequence:

1. **Full scan count** — expects ~35,000 rows across all 7 files.
2. **Partition pruning** — filters using `dir2`/`dir3`/`dir4` virtual columns to read only a single day's file.
3. **Spot check** — fetches 10 sample rows from a specific day.
4. **Region summary** — aggregates revenue and event count by region across all files.
5. **Load to native table** — runs `CREATE TABLE AS SELECT` from the foreign table into `sales_events_td`, a permanent Teradata table with `event_id` as the primary index. Expects ~35,000 rows loaded.

```
Objects created: lakehouse_demo.sales_events_td
```

---

### Demo 04 — NOS Write-back

**File:** `sql/teradata/04_nos_writeback.sql`

Writes rows from the native table back to Silo as Parquet using the `WRITE_NOS` table value function. Demonstrates the **reverse** data flow: Teradata → object store.

Key implementation detail: `WRITE_NOS` requires a *simplified* authorization object (plain `USER`/`PASSWORD`, no `AS DEFINER TRUSTED` clause). A second auth object `minio_write_auth` is created for this purpose.

The export filters `sales_events_td` to the `NORTH` region and writes Snappy-compressed Parquet files to:

```
s3://raw/sales_events_north_export/
```

BTEQ output shows one row per Parquet file written (one per AMP), including the full S3 path, file size in bytes, and row count. A verification foreign table is then created over the export path to confirm the row count.

```
Objects created: lakehouse_demo.minio_write_auth
                 lakehouse_demo.sales_events_nos_out_verify
Silo path:      raw/sales_events_north_export/
```

---

### Demo 05 — OTF DATALAKE Setup

**File:** `sql/teradata/05_otf_setup.sql`

Creates a `DATALAKE` object that connects Teradata to the Apache Polaris REST catalog and the Iceberg data in Silo. This is the OTF equivalent of the NOS foreign table — a single object that provides access to any Iceberg table registered in the catalog.

Two authorization objects are required, and they **must** be created in `TD_SERVER_DB` (not in `lakehouse_demo`). `EXTERNAL SECURITY DEFINER TRUSTED` on a DATALAKE resolves auth objects from `TD_SERVER_DB`:

| Auth object | Purpose |
|---|---|
| `polaris_catalog_auth` | Polaris OAuth2 service principal: `USER` = `POLARIS_SERVICE_CLIENT_ID`, `PASSWORD` = `POLARIS_SERVICE_CLIENT_SECRET` |
| `minio_storage_auth` | Silo credentials for reading Iceberg data files |

`polaris-setup` pins the service principal's credentials to the `.env` values on every run, so these literals only need to match `.env`.

The `DATALAKE` options that matter:

| Option | Value | Why |
|---|---|---|
| `CATALOG_TYPE` / `REST_CATALOG_TYPE` | `rest` / `polaris` | Iceberg REST catalog, Polaris flavour |
| `CATALOG_LOCATION` | `http://<HOST_IP>:8181/api/catalog/` | Polaris REST API as reachable from Teradata |
| `CATALOG_NAME` | `lakehouse_catalog` | Must match `POLARIS_CATALOG_NAME` |
| `CATALOG_HEADERS` | `{"Polaris-Realm":"default-realm"}` | Polaris realm |
| `IDP_TYPE` / `IDP_LOCATION` / `IDP_TOKEN_SCOPE` | `custom` / `…/api/catalog/v1/oauth/tokens` / `PRINCIPAL_ROLE:ALL` | OAuth2 client-credentials against Polaris |
| `STORAGE_LOCATION` | `s3://iceberg/warehouse/` | Warehouse root |
| `STORAGE_ENDPOINT` | `http://<HOST_IP>:9000` | **Required.** Teradata ignores the `s3.endpoint` Polaris vends. Without this, data-file reads go to real AWS S3 and fail with `Error 6321 ... S3, Status Code: 403` (the metadata-only `HELP DATALAKE` still works). |
| `S3_PATH_STYLE_ACCESS` / `S3_SSL_ENABLED` | `true` / `false` | Silo uses path-style URLs over plain HTTP |
| `STORAGE_REGION` | `us-east-1` | Any value. The AWS SDK requires one. |

After setup, the Iceberg table is referenced using a three-part name:

```sql
lakehouse_iceberg.demo.sales_events
--  ↑ DATALAKE    ↑ Polaris namespace  ↑ table name
```

`HELP DATALAKE lakehouse_iceberg` lists the Polaris namespaces visible through the catalog. `demo` should appear after `create_iceberg.py` has run.

```
Objects created: TD_SERVER_DB.polaris_catalog_auth
                 TD_SERVER_DB.minio_storage_auth
                 lakehouse_demo.lakehouse_iceberg (DATALAKE)
```

---

### Demo 06 — OTF Read Validation

**File:** `sql/teradata/06_otf_read_validation.sql`

Validates OTF access and demonstrates Iceberg-specific features not available with raw NOS reads.

Runs seven queries in sequence:

1. **Row count** — counts all rows in the Iceberg table via OTF. Expects 35,000 rows (all 3 days, same as NOS).
2. **Filtered aggregate** — revenue by region for 2024-06-29 to 2024-06-30. NOS pruning uses folder names. Iceberg uses manifest files and column statistics for predicate pushdown. This is the first query that reads manifests in detail, so it's where the Avro-codec problem (Stage 5) would show up.
3. **Load July-01 data into native table** — inserts the 10,000 Iceberg rows for 2024-07-01 into `sales_events_td`, which already holds 35,000 NOS rows. After this step, `sales_events_td` contains 45,000 rows. An explicit column list is required because `sales_events_td` was originally created from the NOS foreign table and includes virtual path columns (`Location`, `dir1`–`dir4`, `var5`) that do not exist in the Iceberg table.
4. **Snapshot history** — queries `TD_SNAPSHOTS()` to list all available Iceberg snapshots. Expects 7 snapshots (one per batch written by `create_iceberg.py`).
5. **Operation history** — queries `TD_HISTORY()` to show the table operation log.
6. **Cross-source comparison** — union of NOS and Iceberg row counts in a single result. Note that the NOS table (`/raw/`) covers both the original `sales_events/` files and the `sales_events_north_export/` write-back directory, so its count will be higher than the raw 35,000.
7. **Time travel** — queries the table as of the 5th snapshot twice: `FOR SNAPSHOT AS OF '<snapshot-id>'` and `FOR SNAPSHOT AS OF TIMESTAMP '<5th commit time>'`. Both expect 25,000 rows (5 × 5,000). The table is rebuilt on every run, so the script doesn't hardcode either value. BTEQ `.EXPORT`s the two queries, generated from `TD_SNAPSHOTS()`, to `/tmp/bteq_06_time_travel.sql` inside the tpt container, then `.RUN`s that file. The output shows the generated queries with that run's snapshot ID and timestamp. This step must stay last in the file, because BTEQ returns to stdin, not to the calling file, after a nested `.RUN`.

### Demo 07 — OTF Write-back

**File:** `sql/teradata/07_otf_writeback.sql`

The OTF counterpart of Demo 04. Teradata writes Iceberg tables through the same `lakehouse_iceberg` DATALAKE, and every write statement commits one Iceberg snapshot in Polaris. Requires TD 20.00.31.x with `JavaOTFFlags = 0` and `DisableMOTF = FALSE`. On 20.00.28.81 the `INSERT` hit an engine bug.

1. **Teradata creates an Iceberg table.** It drops `lakehouse_iceberg.demo.sales_daily_summary` (`PURGE ALL`, which is required for OTF drops) and recreates it with `PARTITIONED BY (event_date)`. That becomes an Iceberg `identity(event_date)` partition, with one data folder per day in Silo.
2. **It fills the table from the native table.** It runs an `INSERT ... SELECT` of daily totals by region and channel from `sales_events_td`. That table holds 2024-07-01 twice (once from NOS in 03 and once from OTF in 06), so the script keeps one row per `event_id`, preferring the NOS copy. The result is 35,000 events in **36 rows**.
3. **It appends to the table PyIceberg created.** It adds a "late-arriving" 2024-07-02 10:00 slot to `demo.sales_events`: 5,000 rows derived from 2024-07-01 10:00, with `event_id` 35001–40000. This is two engines writing to one table, the exact scenario that used to fail. Before appending, it deletes any earlier 2024-07-02 rows, so the script can be re-run. `sales_events` now has **40,000 rows**.
4. **It rolls the new day into the summary.** One `INSERT ... SELECT` reads Iceberg and writes Iceberg, adding 12 rows for **48** in total.
5. **It corrects the data.** An `UPDATE` restates NORTH for 2024-06-29 (×0.90, `revision = 'RESTATED'`, 3 rows). A `DELETE` withdraws the APP channel for 2024-07-02 (4 rows), leaving **44 rows**. Teradata writes these copy-on-write: the snapshots show `overwrite` and contain no delete files.
6. **It shows the history.** `TD_SNAPSHOTS()` and `TD_HISTORY()` show **4 snapshots**: insert, insert, update, delete.

Teradata adds a `teradata.schema` table property recording VARCHAR sizes, and writes zstd-compressed Parquet. Re-running 07 on its own is safe: it rebuilds the summary and replaces the 2024-07-02 slot.

Objects created: `demo.sales_daily_summary` (Iceberg table in Polaris, data under `s3://iceberg/warehouse/demo/sales_daily_summary/`)

---

## Stage 7 — Verify OTF Write-back with PyIceberg

**File:** `scripts/verify_iceberg_writes.py`

Reads both tables with PyIceberg, a second engine, to show that what Teradata wrote is plain, open Iceberg. It fails `run_demo.sh` on any mismatch.

- `demo.sales_events`: 40,000 rows; per-day counts 15,000 / 10,000 / 10,000 / 5,000; the 2024-07-02 slot has `event_id` 35001–40000.
- `demo.sales_daily_summary`: `identity(event_date)` partition spec, 4 snapshots, 44 rows, no APP rows on 2024-07-02, and 3 RESTATED rows. Every row's count and amount must match an independent aggregation of its source. The native rows are checked against the raw NOS Parquet in Silo; the 2024-07-02 rows are checked against `demo.sales_events`.

```
  ✓  row count 40,000 (expected 40,000)
  ...
  ✓  counts and amounts match an independent aggregation of the sources (0 mismatches)

All checks passed: Teradata's Iceberg writes are readable by PyIceberg.
```

---

## Objects Created by the Demo

| Object | Type | Location |
|---|---|---|
| `lakehouse_demo` | Teradata database | Teradata |
| `lakehouse_demo.minio_nos_auth` | Authorization | Teradata |
| `lakehouse_demo.minio_write_auth` | Authorization | Teradata |
| `lakehouse_demo.sales_events_nos` | NOS foreign table | Teradata → Silo `raw/` |
| `lakehouse_demo.sales_events_nos_out_verify` | NOS foreign table | Teradata → Silo `raw/sales_events_north_export/` |
| `lakehouse_demo.sales_events_td` | Native table | Teradata |
| `TD_SERVER_DB.polaris_catalog_auth` | Authorization | Teradata |
| `TD_SERVER_DB.minio_storage_auth` | Authorization | Teradata |
| `lakehouse_iceberg` | DATALAKE | Teradata → Polaris + Silo `iceberg/` |
| `demo.sales_events` | Iceberg table | Polaris catalog, data in Silo (2024-07-02 slot appended by Teradata) |
| `demo.sales_daily_summary` | Iceberg table, created by Teradata | Polaris catalog, data in Silo |
| `raw/sales_events/` | Parquet files | Silo (7 files, ~35,000 rows) |
| `raw/sales_events_north_export/` | Parquet files | Silo (NOS write-back, NORTH region) |
| `iceberg/warehouse/demo/sales_events/` | Iceberg data + metadata | Silo |
| `iceberg/warehouse/demo/sales_daily_summary/` | Iceberg data (`event_date=` folders) + metadata | Silo |

---

## Known Limitations

- **OTF writes need TD 20.00.31.x.** On 20.00.28.81, `INSERT INTO lakehouse_iceberg.demo.sales_events` triggered a database engine bug. `MERGE` isn't supported on OTF tables.
- **Re-running 06 after 07** shows 40,000 Iceberg rows instead of 35,000, because 07 appended 2024-07-02.
- **Literal values in the SQL.** `HOST_IP` appears in `02_nos_foreign_table.sql`, `04_nos_writeback.sql` and `05_otf_setup.sql` (`CATALOG_LOCATION`, `IDP_LOCATION`, `STORAGE_ENDPOINT`). Silo credentials appear in `01`, `04` and `05`, and the Polaris service credentials in `05`. Update them whenever `.env` changes.
- **Polaris catalog endpoint.** The catalog's external S3 endpoint is taken from `HOST_IP` when the catalog is created and never changes afterwards. Teradata doesn't depend on it, because the DATALAKE sets `STORAGE_ENDPOINT` itself. `create_iceberg.py`, however, uses the vended endpoint. After a `HOST_IP` change, recreate the catalog (e.g. `docker compose down -v`).

See [known-issues.md](known-issues.md) for details.
