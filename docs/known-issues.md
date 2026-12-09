# Known Issues

Status as of **2026-12-09**. A full `./reset_demo.sh && ./run_demo.sh` pass completed end to end (NOS 00–04, OTF read 05–06, OTF write 07 and the PyIceberg check) against Teradata 20.00.31.105 on a WSL2 Docker host. The run was unattended (#8 fixed).

| # | Issue | Status |
|---|---|---|
| 1 | Teradata can't reach the WSL2 Docker host over the LAN | **Resolved** (mirrored networking + firewall rules) |
| 2 | WSL2 host can't reach its own `HOST_IP` | **Resolved** (works after #1's fix) |
| 3a | Service principal credentials drift from `.env` | **Resolved** (`polaris-setup` pins them) |
| 3b | Polaris catalog storage endpoint can't be changed after creation | **Open** |
| 4 | `05_otf_setup.sql` claimed Polaris + local S3 is unsupported | **Resolved** (`STORAGE_ENDPOINT` added) |
| 5 | `reset_demo.sh` reported "database not found" when it still existed | **Resolved** (misleading grep fixed; see note) |
| 6 | OTF write-back engine bug | **Resolved** (doesn't occur on 20.00.31.105; Demo 07 added) |
| 7 | PyIceberg deflate manifests break Teradata's OTF reader | **Resolved** (uncompressed manifests) |
| 8 | Hardcoded time-travel timestamp goes stale on every run | **Resolved** (06 generates the queries from `TD_SNAPSHOTS()`) |
| 9 | NOS and Iceberg copies of `event_id` 5001 differ | **Open** (cause unknown, harmless) |
| 10 | `reset_demo.sh` leaves auth objects in `TD_SERVER_DB` | **Open** (harmless: 05 uses `REPLACE AUTHORIZATION`) |

---

## Open

### 3b. Polaris catalog storage endpoint can't be changed after creation

`storageConfigInfo.endpoint` on a Polaris catalog can only be set at creation. A `PUT /catalogs/{name}` with a changed endpoint returns 200 and bumps `entityVersion`, but the endpoint **silently stays the same**. The only way to change it is to delete and recreate the catalog, which also drops all its namespaces and tables.

`polaris-setup` sets the endpoint from `http://${HOST_IP}:9000` on first run. After that it gets a 409 and skips catalog creation. So if `HOST_IP` changes (DHCP renewal, a different demo host), the catalog keeps vending the old endpoint with no error.

**Impact:** Teradata isn't affected, because the `DATALAKE` sets its own `STORAGE_ENDPOINT` (see #4). Clients that use Polaris's vended per-table config are affected, including PyIceberg in `create_iceberg.py`, whose own `s3.endpoint` setting is overridden by the vended value.

**Workaround:** after a `HOST_IP` change, recreate the catalog. Either run `docker compose down -v && docker compose up -d`, which wipes all Silo and Polaris data, or delete the catalog through the management API and re-run `polaris-setup`.

**Suggested fix (not implemented):** have `polaris-setup` GET the existing catalog, compare `storageConfigInfo.endpoint` with the computed external endpoint, and if they differ, recreate the catalog with a clear warning.

### 9. NOS and Iceberg copies of `event_id` 5001 differ

`generate_data.py` (NOS) and `create_iceberg.py` (Iceberg) use the same generator and seed, and 34,999 of 35,000 rows match. `event_id` 5001 (the first row of the 2024-06-29 12:00 slot) doesn't. NOS has `12:13:57 / customer 1291 / product 119 / 178.78`, which matches a replay of the generator. Iceberg has `12:10:45 / customer 3785 / product 46 / 478.99`, and has had it since PyIceberg's first write of that slot. It reproduces on every build. The next row (5002) matches again, so it isn't a shifted random sequence. Not root-caused.

**Impact:** cross-source comparisons by value differ by one row. `07_otf_writeback.sql` prefers the NOS copy when it de-duplicates `sales_events_td`, and `verify_iceberg_writes.py` checks the native summary rows against the raw NOS Parquet, so neither depends on this.

### 10. `reset_demo.sh` leaves auth objects in `TD_SERVER_DB`

The loops that drop "every DATALAKE / auth object in `TD_SERVER_DB`" parse BTEQ output with `awk '/^[[:space:]]+[A-Za-z]/ ...'`. BTEQ prints those result rows without leading whitespace, so the loops find nothing. On 2026-12-09, `polaris_catalog_auth`, `minio_storage_auth` and an old `hms_catalog_auth` survived a reset. The `lakehouse_iceberg` DATALAKE itself is dropped explicitly, so it isn't affected. This is harmless for the demo, because `05_otf_setup.sql` uses `REPLACE AUTHORIZATION`.

---

## Resolved

### 1. Teradata can't reach the WSL2 Docker host over the LAN

**Symptom:** `CREATE FOREIGN TABLE ... LOCATION ('/s3/<HOST_IP>:9000/raw/')` hung indefinitely in BTEQ. Later, `05_otf_setup.sql` failed with `Error 7825 ... ICEBERG_IMPORT ... Connect to http://<HOST_IP>:8181 failed: Connection timed out`.

**Cause:** under WSL2's default NAT networking, LAN traffic arriving at the Windows host isn't forwarded into the WSL VM. Switching to mirrored networking fixed the routing, but inbound packets were still silently dropped. A connection from inside WSL got an instant RST, while Teradata's attempt from the LAN hung, which points to a firewall drop. Two firewalls were involved: Windows Defender, and WSL's mirrored-mode Hyper-V firewall, whose `DefaultInboundAction` is `Block`. At first only port 9000 had a rule, so NOS worked and OTF (8181) didn't.

**Fix (2026-12-09):**

1. Set `networkingMode=mirrored` under `[wsl2]` in `%UserProfile%\.wslconfig`, then run `wsl --shutdown` from Windows.
2. Add inbound rules from an elevated PowerShell:

```powershell
New-NetFirewallRule -DisplayName "MinIO 9000 LAN" -Direction Inbound -Protocol TCP -LocalPort 9000 -Action Allow -Profile Any
New-NetFirewallRule -DisplayName "Polaris 8181-8182 LAN" -Direction Inbound -Protocol TCP -LocalPort 8181,8182 -Action Allow -Profile Any
New-NetFirewallRule -DisplayName "Silo console 9001 LAN" -Direction Inbound -Protocol TCP -LocalPort 9001 -Action Allow -Profile Any
New-NetFirewallHyperVRule -Name "WSL-Lakehouse-In" -DisplayName "WSL lakehouse ports" -Direction Inbound `
  -VMCreatorId '{40E0AC32-46A5-438A-A0B2-2B479E8F2E90}' -Protocol TCP -LocalPorts 8181,8182,9000,9001 -Action Allow
```

The VMCreatorId is WSL's (see `Get-NetFirewallHyperVVMSetting`). No `netsh portproxy` is needed with mirrored mode. Verified from the Teradata node: `curl http://<HOST_IP>:8181/api/catalog/v1/config` returns `401`, which means reachable.

DHCP renewals have changed the Windows host's LAN IP before (`.231` → `.242`). When that happens, update `HOST_IP`, the SQL scripts, and the Polaris catalog (#3b).

### 2. WSL2 host can't reach its own `HOST_IP`

Scripts that run on the Docker host used `HOST_IP` to reach local services, which fails on WSL2. They were switched to `localhost` (commit `8a2e000`).

`create_iceberg.py` kept failing for a while afterwards (`curlCode: 7 ... <HOST_IP> port 9000`). Polaris vends its catalog's external endpoint (`HOST_IP:9000`) to PyIceberg, overriding the script's `localhost` setting. With mirrored networking and the firewall rules from #1, the host can now reach its own `HOST_IP:9000` (re-checked 2026-12-09: `200`), so this works.

### 3a. Service principal credentials drift from `.env`

On a fresh `polaris-db`, Polaris ignores the `clientId`/`clientSecret` supplied when the principal is created and issues its own. A persisted principal keeps whatever pair it was issued. In both cases `.env` and `05_otf_setup.sql` fell out of sync, and `create_iceberg.py` failed with `401` / `unauthorized_client`. This happened three times.

**Fix:** `polaris-setup` now calls `POST /api/management/v1/principals/{name}/reset` with the configured `POLARIS_SERVICE_CLIENT_ID`/`SECRET` on every run (commit `923fd6d`). Polaris honours the supplied pair on reset, so `.env` is authoritative. Verified on a fresh volume and on a re-run.

### 4. `05_otf_setup.sql` claimed Polaris + local S3 reads aren't supported

The script's header used to say local MinIO/S3-compatible storage wasn't supported with `rest_catalog_type('polaris')`. In fact the DDL was missing options. With `STORAGE_ENDPOINT('http://<HOST_IP>:9000')`, `S3_PATH_STYLE_ACCESS('true')` and `S3_SSL_ENABLED('false')`, reads from Silo work (`COUNT(*)` = 35,000).

Without those options, `HELP DATALAKE` works because it only touches the catalog, but data-file reads fail with `Error 6321 OTF Error: null (Service: S3, Status Code: 403 ...)`. The AWS-style request ID shows that Teradata sent the request to real AWS S3 and ignored the `s3.endpoint` Polaris vends. Fixed in commit `f910f70`.

### 5. `reset_demo.sh` reported "database not found" when it still existed

On 2026-08-19, `reset_demo.sh` printed `DROP DATABASE lakehouse_demo — not found, skipping`. The next `00_setup_database.sql` then failed with `Failure 5612 ... already exists`. A leftover `sales_events_view`, which isn't in `reset_demo.sh`'s drop list, was present in `lakehouse_demo` at the time.

Teradata's `DROP DATABASE` only works on an empty database, so any object the script doesn't know about blocks the drop. Its output check (`grep "not found|3807|5495"`) is broad enough to misreport the failure. Not root-caused. The 2026-12-09 full run didn't hit it (step 00 succeeded after the reset). If it recurs, drop the extra objects by hand, or run `DELETE DATABASE lakehouse_demo;` before the drop.

**Root cause (2026-12-09):** `drop_td` decided "not found" with `grep -qi "...|3807|5495"`. BTEQ echoes the `.SET ERRORLEVEL 3807 SEVERITY 0` commands that `drop_td` sends, so **every** drop matched and was reported as "not found, skipping", whether it succeeded or not. A real failure, such as a `DROP DATABASE` blocked by an unknown object, was hidden the same way. The "unexpected error" check had the same flaw with a bare `Error` pattern. **Fix:** both checks now match only BTEQ's `*** Failure|Error <code>` lines (3802/3807/5495 or "does not exist" count as not found). Tested against a missing table (skip), an existing table (ok) and bad SQL (error). The underlying risk remains: any object the script doesn't know about will block `DROP DATABASE lakehouse_demo`. With the fix, that now shows as an error instead of a skip.

### 6. OTF write-back engine bug

On TD 20.00.28.81, `INSERT INTO lakehouse_iceberg.demo.sales_events` triggered a database engine bug, so the demo used NOS `WRITE_NOS` for write-back instead. It's unknown whether the bug was tracked upstream.

**Retested 2026-12-09 on 20.00.31.105: doesn't occur.** These all worked, against both a Teradata-created table and the PyIceberg-created `sales_events`:
- `CREATE TABLE` (including `PARTITIONED BY` / `PARTITION BY`, which become Iceberg `identity` partitions)
- `CREATE TABLE ... AS (...) WITH DATA`
- `INSERT ... VALUES` and `INSERT ... SELECT`
- `UPDATE` and `DELETE`

PyIceberg read every result correctly. `07_otf_writeback.sql` and `scripts/verify_iceberg_writes.py` now demonstrate it.

Things learned along the way:
- `DROP TABLE` on an OTF table needs `PURGE ALL` or `NO PURGE` (otherwise Failure 4893). Dropping a missing table raises 7825 (`TD_OTFDB.ICEBERG_EXPORT ... Table does not exist`).
- `UPDATE` and `DELETE` are copy-on-write: Teradata rewrites the affected data files and creates no delete files.
- A `DELETE` that matches no rows commits no snapshot.
- Teradata writes zstd Parquet and adds a `teradata.schema` table property recording VARCHAR sizes (`VARCHAR(20)` is stored as size 40).
- CTAS warns 5962 (Latin is converted to Unicode) and widens `SUM(DECIMAL(10,2))` to `decimal(15,2)`.
- `FOR SNAPSHOT AS OF '<id>'` needs the ID quoted (otherwise 3707).
- `SHOW TABLE` with a 3-part name is a syntax error (3706).
- `HELP DATALAKE dl.db` isn't supported ("Database should be TD_SERVER_DB").

### 7. PyIceberg deflate manifests break Teradata's OTF reader

**Symptom:** in `06_otf_read_validation.sql`, `COUNT(*)` worked but the filtered aggregate failed with `Error 4952 Native Object Store internal error: Exception while building manifest file descriptors: Error while decompressing AVRO data`.

**Cause:** a PyIceberg 0.11.1 bug. `pyiceberg/avro/codecs/deflate.py` builds raw deflate as `zlib.compress(data)[2:-1]`. That strips only 1 of zlib's 4 Adler-32 trailer bytes, leaving 3 bytes of garbage after every Avro block. Python and Java inflaters ignore trailing bytes; Teradata's reader doesn't.

**Fix:** `create_iceberg.py` sets `write.avro.compression-codec = null`, so manifests are written uncompressed (commit `f910f70`). Revisit this if a later PyIceberg release fixes the codec.

### 8. Hardcoded time-travel timestamp

`06_otf_read_validation.sql` used `FOR SNAPSHOT AS OF TIMESTAMP '<literal>'`. `create_iceberg.py` drops and recreates the table on every `run_demo.sh`, so the snapshot times changed every run, and the literal had to be updated by hand. On a fresh build the stale literal predated every snapshot, so 06 failed with `Failure 6302 ... Cannot find snapshot at or before ...` and `run_demo.sh` stopped before 07.

**Fix (2026-12-09):** 06 now generates its time-travel queries at run time. BTEQ `.EXPORT REPORT`s two `SELECT`s built from `TD_SNAPSHOTS()` (5th row by `timestampMSecs`) to `/tmp/bteq_06_time_travel.sql` in the tpt container, then `.RUN`s that file. One query uses the snapshot ID, the other the commit timestamp. Verified with an unattended `./reset_demo.sh && ./run_demo.sh`: both return 25,000. BTEQ details that matter:
- The ID must be a quoted string literal (`AS OF '<id>'`); a bare integer fails with 3707.
- `timestampMSecs` is epoch milliseconds in UTC. `TO_TIMESTAMP(ms / 1000)` gives the seconds, and the remainder is appended as `.mmm`.
- `.SET FORMAT OFF` and `.SET TITLEDASHES OFF` with `(TITLE '')` keep page headers and titles out of the exported file.
- `.EXPORT` **appends** to an existing file, so the script runs `.OS rm -f` on it first.
- After a nested `.RUN` reaches EOF, BTEQ returns to **stdin**, not the calling file. The time-travel step must therefore stay last in 06.
