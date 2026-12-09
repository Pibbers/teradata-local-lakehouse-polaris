# Plan: OTF write-back demo (Demo 07)

Branch: `feature/otf-write-demo` · Drafted 2026-12-09

## Status: implemented 2026-12-09

Built as planned. The first verification run stopped at 06 on the stale time-travel literal (#8), which was then fixed. An unattended `./reset_demo.sh && ./run_demo.sh` now passes end to end. 07 was also run twice in a row to confirm it's safe to re-run. Changes from the plan:
- 07's de-duplication of `sales_events_td` prefers the NOS copy, and the verifier checks the native summary rows against the raw NOS Parquet rather than Iceberg. The reason is a pre-existing data mismatch on `event_id` 5001 (known-issues #9).
- #8 is fixed: 06 generates its time-travel queries from `TD_SNAPSHOTS()` at run time (snapshot ID and timestamp forms).
- Fixed `reset_demo.sh`'s misreporting of Teradata drops, which was the root cause of #5. Logged a related leftover-auth-object issue as #10.
- The missing-OTF-table DROP error is 7825, ignored only around that one statement.

## Goal

Close the gap in known issue #6. Show Teradata **writing** Iceberg tables through the Polaris `DATALAKE`, and show that another engine (PyIceberg) can read what Teradata wrote. This is the OTF counterpart to Demo 04 (`WRITE_NOS`).

## Research findings (spike on TD 20.00.31.105, 2026-12-09)

Probes ran against scratch tables in `lakehouse_iceberg.demo`. The scratch tables have been purged since.

| Operation | Result |
|---|---|
| `CREATE TABLE lakehouse_iceberg.demo.t (...)` | Works. Creates the table in Polaris with format-version 2 and zstd Parquet. |
| `CREATE TABLE ... PARTITIONED BY (event_date)` / `PARTITION BY (region)` | Both work and give an Iceberg `identity` partition spec. |
| `CREATE TABLE ... AS (SELECT ...) WITH DATA` (CTAS) | Works. Warning 5962: Latin is converted to Unicode. `SUM(DECIMAL(10,2))` became `decimal(15,2)`. |
| `INSERT ... VALUES` / `INSERT ... SELECT` | Both work, on a Teradata-created table **and** on the PyIceberg-created `sales_events`. The 20.00.28.81 engine bug doesn't reproduce. |
| `UPDATE` / `DELETE` | Work. They are copy-on-write: snapshots show `overwrite`/`delete` and no delete files. |
| `TD_SNAPSHOTS()` | One snapshot per write statement. |
| `FOR SNAPSHOT AS OF TIMESTAMP '...'` | Works on Teradata-written snapshots. |
| `FOR SNAPSHOT AS OF '<snapshot-id>'` | Works. The ID **must be a string literal**; a bare integer gives error 3707. |
| PyIceberg reading Teradata-written tables | Row counts and values match, including the UPDATEd row. |
| `DROP TABLE dl.db.t` | **Fails with 4893.** It needs `PURGE ALL` (removes it from Polaris and deletes the Silo files, verified) or `NO PURGE`. |
| `SHOW TABLE dl.db.t` | Not supported with 3-part names (3706). |
| `HELP DATALAKE dl.db` | Not supported: "Database should be TD_SERVER_DB". |

Other things seen:
- Teradata adds a `teradata.schema` table property that records VARCHAR sizes. `VARCHAR(20)` is stored as size 40.
- MERGE isn't supported on OTF tables (see `setup-td-express-20.md`, flag 282). It's out of scope.
- Writes depend on DBS Control flags 732=0 and 282=FALSE, which are already in `setup-td-express-20.md`.
- Side effect of the spike: `demo.sales_events` now has 2 extra snapshots (one INSERT and one DELETE of the same row; net rows unchanged). The next `run_demo.sh` rebuilds the table anyway.

## Design

Two write stories, both re-runnable:

1. **Teradata creates and owns an Iceberg table.** It publishes a curated data product, `demo.sales_daily_summary`, partitioned by `event_date` and built from the native `sales_events_td`. That native table already combines NOS and OTF data, so this shows the whole loop.
2. **Teradata appends to a table another engine created.** It adds a "late-arriving" 2024-07-02 slot to the PyIceberg-built `demo.sales_events`. This shows multi-engine writes to one table, and it's the exact scenario from known issue #6.

Then UPDATE and DELETE on the summary table (a data correction), `TD_SNAPSHOTS`/`TD_HISTORY` to show the history this produced, and a PyIceberg read-back from the host.

## Work items

### 1. `sql/teradata/07_otf_writeback.sql` (new)
1. `DROP TABLE lakehouse_iceberg.demo.sales_daily_summary PURGE ALL;` with errors suppressed, so the script can be re-run. **TODO:** find the error code for a missing OTF table and add it to `.SET ERRORLEVEL`, rather than suppressing everything.
2. `CREATE TABLE lakehouse_iceberg.demo.sales_daily_summary (event_date DATE NOT NULL, region VARCHAR(10), channel VARCHAR(10), event_count BIGINT, total_amount DECIMAL(15,2)) PARTITIONED BY (event_date);`
   Use an explicit DDL plus `INSERT ... SELECT` rather than CTAS, so the partition spec and types are controlled (no Unicode warning, no inferred decimal).
3. `INSERT ... SELECT` from `lakehouse_demo.sales_events_td`, grouped by date/region/channel.
4. The late-arriving append into `demo.sales_events`. First `DELETE ... WHERE event_date = DATE '2024-07-02'` (so re-runs are idempotent). Then insert about 5,000 rows derived from the 2024-07-01 rows: dates shifted +1 day, `event_id + 100000`, same pattern as `generate_data.py` slots.
5. Correction: `UPDATE ... SET total_amount = ...` for one region/day, plus `DELETE` of one channel/day.
6. `TD_SNAPSHOTS` and `TD_HISTORY` on the summary table, then count queries that check the results.
7. Optional time travel on the summary table. It has the same hardcoded-literal problem as known issue #8, so either leave it out or solve #8 generically first (see open questions).

### 2. `scripts/verify_iceberg_writes.py` (new)
A PyIceberg read-back from the host using the same catalog config as `create_iceberg.py`. Pull the catalog setup into a small shared helper, or copy it. It should:
- print the snapshot list (operation, total-records) and the partition spec of `demo.sales_daily_summary`;
- confirm that `demo.sales_events` row count = 40,000 and that the 2024-07-02 slot is present;
- exit non-zero on a mismatch so `run_demo.sh` fails loudly.

### 3. `run_demo.sh`
- Add `run_bteq "07 — OTF write-back (Teradata → Iceberg)" sql/teradata/07_otf_writeback.sql`.
- Add a final step that runs `python3 scripts/verify_iceberg_writes.py`. Renumber the steps from 6 to 7 and update the end summary (new Polaris table and Silo path).
- Ordering: 07 runs **after** 06. 06's expected counts (35,000, and time travel at 25,000) stay valid because the 2024-07-02 append comes later.

### 4. `reset_demo.sh`
- Polaris step: replace the hard-coded `sales_events` drop with a loop over `GET .../namespaces/demo/tables`, keeping the existing purge-then-plain-drop fallback for each table. Otherwise `DROP namespace` fails on a non-empty namespace, and a stale `sales_daily_summary` entry survives.
- Teradata step: no change needed. Polaris tables aren't Teradata objects, and dropping the DATALAKE doesn't touch them.

### 5. Docs
- `README.md`: intro bullet ("OTF ... read **and write**"), file tree, Known Limitations (remove the OTF write bullet, add the `DROP ... PURGE ALL` note), troubleshooting rows for 4893 and 3707.
- `docs/demo-walkthrough.md`: new "Demo 07 — OTF Write-back" section, objects table (`demo.sales_daily_summary`, `iceberg/warehouse/demo/sales_daily_summary/`), Known Limitations.
- `docs/known-issues.md`: move #6 to **Resolved**. Not reproducible on 20.00.31.105; record the spike evidence and the minimum-version note.
- Optional: update the architecture diagram's arrow from Teradata to Iceberg to show it's two-way.

## Verification
1. `./reset_demo.sh && ./run_demo.sh` passes cleanly end to end.
2. Re-run `07` alone (BTEQ) twice. Results should be the same each time (idempotent).
3. `verify_iceberg_writes.py` passes. Spot-check the Silo console for partition folders `event_date=...` under `sales_daily_summary/data/`.
4. Run `./reset_demo.sh` again and confirm that Polaris `demo` has no tables and Silo `iceberg/` is empty.

## Open questions
- Which error code means "OTF table not found" on `DROP`? Needed for a clean `.SET ERRORLEVEL`.
- Should time travel be included in 07? Fixing #8 (for example, a BTEQ two-step that reads `TD_SNAPSHOTS` and generates the `AS OF` query) would cover 06 and 07 together. Suggest a separate follow-up.
- Should the demo state a minimum Teradata version for OTF writes (20.00.31.x)? It depends on whether 20.00.28.81 is still a target.
