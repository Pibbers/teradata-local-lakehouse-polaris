# Known Issues

Status as of **2026-12-09**. A full `./reset_demo.sh && ./run_demo.sh` pass completed end to end (NOS 00–04 and OTF 05–06) against Teradata 20.00.31.105 on a WSL2 Docker host.

| # | Issue | Status |
|---|---|---|
| 1 | Teradata can't reach the WSL2 Docker host over the LAN | **Resolved** (mirrored networking + firewall rules) |
| 2 | WSL2 host can't reach its own `HOST_IP` | **Resolved** (works after #1's fix) |
| 3a | Service principal credentials drift from `.env` | **Resolved** (`polaris-setup` pins them) |
| 3b | Polaris catalog storage endpoint can't be changed after creation | **Open** |
| 4 | `05_otf_setup.sql` claimed Polaris + local S3 is unsupported | **Resolved** (`STORAGE_ENDPOINT` added) |
| 5 | `reset_demo.sh` reported "database not found" when it still existed | **Not reproduced** |
| 6 | OTF write-back engine bug | **Open** (not retested on 20.00.31.105) |
| 7 | PyIceberg deflate manifests break Teradata's OTF reader | **Resolved** (uncompressed manifests) |
| 8 | Hardcoded time-travel timestamp goes stale on every run | **Open** (manual step after each run) |

---

## Open

### 3b. Polaris catalog storage endpoint can't be changed after creation

`storageConfigInfo.endpoint` on a Polaris catalog can only be set at creation. A `PUT /catalogs/{name}` with a changed endpoint returns 200 and bumps `entityVersion`, but the endpoint **silently stays the same**. The only way to change it is to delete and recreate the catalog, which also drops all its namespaces and tables.

`polaris-setup` sets the endpoint from `http://${HOST_IP}:9000` on first run. After that it gets a 409 and skips catalog creation. So if `HOST_IP` changes (DHCP renewal, a different demo host), the catalog keeps vending the old endpoint with no error.

**Impact:** Teradata isn't affected, because the `DATALAKE` sets its own `STORAGE_ENDPOINT` (see #4). Clients that use Polaris's vended per-table config are affected, including PyIceberg in `create_iceberg.py`, whose own `s3.endpoint` setting is overridden by the vended value.

**Workaround:** after a `HOST_IP` change, recreate the catalog. Either run `docker compose down -v && docker compose up -d`, which wipes all Silo and Polaris data, or delete the catalog through the management API and re-run `polaris-setup`.

**Suggested fix (not implemented):** have `polaris-setup` GET the existing catalog, compare `storageConfigInfo.endpoint` with the computed external endpoint, and if they differ, recreate the catalog with a clear warning.

### 6. OTF write-back engine bug

`INSERT INTO lakehouse_iceberg.demo.sales_events` triggered a database engine bug on TD 20.00.28.81, so the demo uses NOS `WRITE_NOS` for write-back instead. It hasn't been retested on 20.00.31.105. It's also unknown whether the bug is version-specific or tracked upstream.

### 8. Hardcoded time-travel timestamp

`06_otf_read_validation.sql` query 6 uses `FOR SNAPSHOT AS OF TIMESTAMP '<literal>'`. `create_iceberg.py` drops and recreates the table on every `run_demo.sh`, so the snapshot times change every run. The literal has to be updated by hand to fall between the 5th and 6th `committed_at` values from `TD_SNAPSHOTS()`.

The literal is currently `2026-12-09 12:10:38.33`, between the 5th (12:10:38.247 UTC) and 6th (12:10:38.419 UTC) snapshots of the table built on 2026-12-09. It was verified on TD 20.00.31.105 to return 25,000 rows. Teradata interprets the literal as UTC here.

---

## Not reproduced

### 5. `reset_demo.sh` reported "database not found" when it still existed

On 2026-08-19, `reset_demo.sh` printed `DROP DATABASE lakehouse_demo — not found, skipping`. The next `00_setup_database.sql` then failed with `Failure 5612 ... already exists`. A leftover `sales_events_view`, which isn't in `reset_demo.sh`'s drop list, was present in `lakehouse_demo` at the time.

Teradata's `DROP DATABASE` only works on an empty database, so any object the script doesn't know about blocks the drop. Its output check (`grep "not found|3807|5495"`) is broad enough to misreport the failure. Not root-caused. The 2026-12-09 full run didn't hit it (step 00 succeeded after the reset). If it recurs, drop the extra objects by hand, or run `DELETE DATABASE lakehouse_demo;` before the drop.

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

### 7. PyIceberg deflate manifests break Teradata's OTF reader

**Symptom:** in `06_otf_read_validation.sql`, `COUNT(*)` worked but the filtered aggregate failed with `Error 4952 Native Object Store internal error: Exception while building manifest file descriptors: Error while decompressing AVRO data`.

**Cause:** a PyIceberg 0.11.1 bug. `pyiceberg/avro/codecs/deflate.py` builds raw deflate as `zlib.compress(data)[2:-1]`. That strips only 1 of zlib's 4 Adler-32 trailer bytes, leaving 3 bytes of garbage after every Avro block. Python and Java inflaters ignore trailing bytes; Teradata's reader doesn't.

**Fix:** `create_iceberg.py` sets `write.avro.compression-codec = null`, so manifests are written uncompressed (commit `f910f70`). Revisit this if a later PyIceberg release fixes the codec.
