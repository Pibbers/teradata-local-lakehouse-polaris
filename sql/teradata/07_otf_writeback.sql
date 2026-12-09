-- =============================================================
-- 07_otf_writeback.sql
-- OTF write-back: Teradata WRITES Iceberg tables through the
-- Polaris DATALAKE. The OTF counterpart of 04 (WRITE_NOS).
--
--   A. Teradata creates and owns a new, partitioned Iceberg table
--      (lakehouse_iceberg.demo.sales_daily_summary) built from the
--      native table.
--   B. Teradata appends a late-arriving 2024-07-02 slot to the
--      Iceberg table PyIceberg created (demo.sales_events), so two
--      engines write to one table, then rolls that day into the
--      summary (Iceberg -> Iceberg in one statement).
--   C. A data correction with UPDATE and DELETE (copy-on-write:
--      Teradata rewrites the affected data files, no delete files).
--   D. Snapshot history of the new table.
--
-- Every write statement commits one Iceberg snapshot in Polaris.
-- scripts/verify_iceberg_writes.py then reads both tables back with
-- PyIceberg to show the result is plain, open Iceberg.
--
-- Prerequisites: 05 (DATALAKE) and 06 (loads 2024-07-01 into
--   sales_events_td) have run. Safe to re-run on its own: the
--   summary table is dropped and rebuilt, and the 2024-07-02 slot
--   is deleted before it is re-appended.
-- Requires: DBS Control 732 = 0 and 282 = FALSE (setup-td-express-20.md).
--   Verified on TD 20.00.31.105 (20.00.28.81 hit an engine bug).
-- =============================================================

-- ── A. Teradata-created Iceberg table ─────────────────────────

-- An OTF DROP needs PURGE ALL (remove from Polaris AND delete the
-- files in Silo) or NO PURGE (catalog entry only); a bare DROP TABLE
-- fails with 4893. A missing table surfaces as 7825 (TD_OTFDB
-- ICEBERG_EXPORT "Table does not exist"), ignored here only.
.SET ERRORLEVEL 7825 SEVERITY 0
DROP TABLE lakehouse_iceberg.demo.sales_daily_summary PURGE ALL;
.SET ERRORLEVEL 7825 SEVERITY 8

-- PARTITIONED BY becomes an Iceberg identity partition on event_date
-- (one data folder per day in Silo). Explicit DDL rather than CTAS
-- keeps the types and partition spec under our control.
CREATE TABLE lakehouse_iceberg.demo.sales_daily_summary (
  event_date    DATE NOT NULL,
  region        VARCHAR(10) NOT NULL,
  channel       VARCHAR(10) NOT NULL,
  event_count   BIGINT,
  total_amount  DECIMAL(15,2),
  source        VARCHAR(20),
  revision      VARCHAR(12)
)
PARTITIONED BY (event_date);

-- Populate from the native table. sales_events_td holds 2024-07-01
-- twice (once from NOS in 03, once from OTF in 06), so keep one row
-- per event_id, preferring the NOS copy (OTF-loaded rows have no
-- Location): 35,000 events -> 3 days x 4 regions x 3 channels = 36 rows.
INSERT INTO lakehouse_iceberg.demo.sales_daily_summary
SELECT event_date,
       region,
       channel,
       COUNT(*)      AS event_count,
       SUM(amount)   AS total_amount,
       'TERADATA_NATIVE',
       'ORIGINAL'
FROM (
  SELECT event_id, event_date, region, channel, amount
  FROM   lakehouse_demo.sales_events_td
  QUALIFY ROW_NUMBER() OVER (
            PARTITION BY event_id
            ORDER BY CASE WHEN Location IS NULL THEN 1 ELSE 0 END
          ) = 1
) AS dedup
GROUP BY 1, 2, 3;

SELECT COUNT(*)         AS summary_rows,
       SUM(event_count) AS summary_events
FROM   lakehouse_iceberg.demo.sales_daily_summary;

-- ── B. Append to the PyIceberg-created table ──────────────────

-- Re-run safety: remove any previous 2024-07-02 slot first.
DELETE FROM lakehouse_iceberg.demo.sales_events
WHERE  event_date = DATE '2024-07-02';

-- A late-arriving 10:00 slot for 2024-07-02, derived from the
-- 2024-07-01 10:00 slot: shifted one day, event_ids 35001-40000.
INSERT INTO lakehouse_iceberg.demo.sales_events
  (event_id, event_ts, event_date, event_hour, customer_id, product_id, amount, channel, region)
SELECT event_id + 10000,
       event_ts + INTERVAL '1' DAY,
       event_date + INTERVAL '1' DAY,
       event_hour,
       customer_id,
       product_id,
       amount,
       channel,
       region
FROM   lakehouse_iceberg.demo.sales_events
WHERE  event_date = DATE '2024-07-01'
AND    event_hour = 10;

-- 35,000 PyIceberg rows + 5,000 Teradata rows = 40,000
SELECT event_date, COUNT(*) AS event_count
FROM   lakehouse_iceberg.demo.sales_events
GROUP BY 1
ORDER BY 1;

-- Roll the new day into the summary, reading and writing Iceberg in
-- one statement (12 more rows -> 48).
INSERT INTO lakehouse_iceberg.demo.sales_daily_summary
SELECT event_date,
       region,
       channel,
       COUNT(*),
       SUM(amount),
       'ICEBERG_LATE_ARRIVAL',
       'ORIGINAL'
FROM   lakehouse_iceberg.demo.sales_events
WHERE  event_date = DATE '2024-07-02'
GROUP BY 1, 2, 3;

-- ── C. Data correction: UPDATE and DELETE ─────────────────────

-- Restate NORTH revenue for 2024-06-29 (a 10% rebate applied after the fact).
UPDATE lakehouse_iceberg.demo.sales_daily_summary
SET    total_amount = CAST(total_amount * 0.90 AS DECIMAL(15,2)),
       revision     = 'RESTATED'
WHERE  event_date = DATE '2024-06-29'
AND    region     = 'NORTH';

-- Withdraw the APP channel for the late-arriving day (feed under
-- investigation): removes 4 rows -> 44.
DELETE FROM lakehouse_iceberg.demo.sales_daily_summary
WHERE  event_date = DATE '2024-07-02'
AND    channel    = 'APP';

SELECT event_date,
       source,
       revision,
       COUNT(*)          AS summary_rows,
       SUM(event_count)  AS events,
       SUM(total_amount) AS revenue
FROM   lakehouse_iceberg.demo.sales_daily_summary
GROUP BY 1, 2, 3
ORDER BY 1, 2, 3;

-- ── D. Iceberg history of the Teradata-written table ──────────

-- Four snapshots: INSERT (native), INSERT (late arrival), UPDATE, DELETE.
SELECT * FROM TD_SNAPSHOTS(ON lakehouse_iceberg.demo.sales_daily_summary) AS snapshots;

SELECT * FROM TD_HISTORY(ON lakehouse_iceberg.demo.sales_daily_summary) AS history;
