"""
Verify Teradata's OTF write-back (sql/teradata/07_otf_writeback.sql) from a
second engine: read the Iceberg tables Teradata wrote with PyIceberg.

Checks:
  demo.sales_events         40,000 rows; the 2024-07-02 slot Teradata
                            appended (event_ids 35001-40000) is present.
  demo.sales_daily_summary  Teradata-created, partitioned by event_date;
                            44 rows whose counts/amounts match an
                            independent aggregation of their sources (the
                            raw NOS Parquet in Silo for the native rows,
                            demo.sales_events for 2024-07-02), including the
                            UPDATE (NORTH 2024-06-29 x 0.90) and DELETE (APP
                            on 2024-07-02).

Exits non-zero on any mismatch so run_demo.sh fails loudly.

Usage:
    python scripts/verify_iceberg_writes.py
"""

import sys
from collections import defaultdict
from datetime import date
from decimal import Decimal, ROUND_HALF_UP

import pyarrow.dataset as ds
from pyarrow import fs

from iceberg_catalog import MINIO_PASS, MINIO_PORT, MINIO_USER, get_catalog

NAMESPACE = "demo"
EVENTS    = f"{NAMESPACE}.sales_events"
SUMMARY   = f"{NAMESPACE}.sales_daily_summary"

LATE_DAY        = date(2024, 7, 2)
RESTATED_DAY    = date(2024, 6, 29)
RESTATED_REGION = "NORTH"
RESTATE_FACTOR  = Decimal("0.90")
WITHDRAWN       = "APP"

EXPECTED_DAY_COUNTS = {
    date(2024, 6, 29): 15000,
    date(2024, 6, 30): 10000,
    date(2024, 7, 1):  10000,
    LATE_DAY:           5000,
}
EXPECTED_SUMMARY_ROWS = 44
CENT = Decimal("0.01")
RAW_PATH = "raw/sales_events"   # NOS source files written by generate_data.py

failures: list[str] = []


def check(ok: bool, msg: str) -> None:
    print(f"  {'✓' if ok else '✗'}  {msg}")
    if not ok:
        failures.append(msg)


def show_snapshots(table) -> None:
    for s in table.snapshots():
        props = s.summary.additional_properties if s.summary else {}
        op = s.summary.operation.value if s.summary else "?"
        print(f"     snapshot {s.snapshot_id:>20}  {op:<9}  "
              f"total-records={props.get('total-records', '?')}")


def aggregate(rows, into) -> None:
    for r in rows:
        key = (r["event_date"], r["region"], r["channel"])
        into[key][0] += 1
        into[key][1] += r["amount"]


def read_raw_nos_rows() -> list[dict]:
    """The Parquet files the native table was loaded from (via NOS in 03)."""
    s3 = fs.S3FileSystem(
        access_key=MINIO_USER, secret_key=MINIO_PASS,
        endpoint_override=f"localhost:{MINIO_PORT}", scheme="http",
        region="us-east-1",
    )
    dataset = ds.dataset(RAW_PATH, filesystem=s3, format="parquet")
    return dataset.to_table(
        columns=["event_date", "region", "channel", "amount"]
    ).to_pylist()


def main() -> int:
    catalog = get_catalog()

    # ── demo.sales_events: PyIceberg-created, Teradata-appended ──
    print(f"\n{EVENTS}  (created by PyIceberg, appended to by Teradata)")
    events = catalog.load_table(EVENTS)
    show_snapshots(events)
    rows = events.scan(
        selected_fields=("event_id", "event_date", "region", "channel", "amount")
    ).to_arrow().to_pylist()

    check(len(rows) == 40000, f"row count {len(rows):,} (expected 40,000)")
    day_counts: dict = defaultdict(int)
    for r in rows:
        day_counts[r["event_date"]] += 1
    check(dict(day_counts) == EXPECTED_DAY_COUNTS,
          f"rows per day {sorted((str(d), n) for d, n in day_counts.items())}")
    late_ids = sorted(r["event_id"] for r in rows if r["event_date"] == LATE_DAY)
    check(bool(late_ids) and late_ids[0] == 35001 and late_ids[-1] == 40000
          and len(late_ids) == 5000,
          f"Teradata-appended 2024-07-02 slot: event_ids "
          f"{late_ids[0] if late_ids else '-'}..{late_ids[-1] if late_ids else '-'}")

    # Independent aggregation of each summary row's source: the raw NOS
    # Parquet for the native rows, the Iceberg table for the late day.
    expected: dict = defaultdict(lambda: [0, Decimal("0")])
    raw_rows = read_raw_nos_rows()
    print(f"\n{RAW_PATH}  (NOS source of the native rows: {len(raw_rows):,} rows)")
    aggregate(raw_rows, expected)
    aggregate((r for r in rows if r["event_date"] == LATE_DAY), expected)

    # ── demo.sales_daily_summary: created entirely by Teradata ──
    print(f"\n{SUMMARY}  (created and written by Teradata)")
    summary = catalog.load_table(SUMMARY)
    show_snapshots(summary)
    spec = summary.spec()
    spec_cols = [(summary.schema().find_column_name(f.source_id), str(f.transform))
                 for f in spec.fields]
    print(f"     partition spec: {spec_cols}")
    check(spec_cols == [("event_date", "identity")],
          "partitioned by identity(event_date)")
    check(len(summary.snapshots()) == 4,
          f"{len(summary.snapshots())} snapshots (expected 4: insert, insert, update, delete)")

    srows = summary.scan().to_arrow().to_pylist()
    check(len(srows) == EXPECTED_SUMMARY_ROWS,
          f"row count {len(srows)} (expected {EXPECTED_SUMMARY_ROWS})")
    check(not any(r["event_date"] == LATE_DAY and r["channel"] == WITHDRAWN for r in srows),
          f"DELETE applied: no {WITHDRAWN} rows for {LATE_DAY}")

    mismatches = 0
    restated = 0
    for r in srows:
        key = (r["event_date"], r["region"], r["channel"])
        exp_count, exp_amount = expected.get(key, (None, None))
        is_restated = r["event_date"] == RESTATED_DAY and r["region"] == RESTATED_REGION
        if is_restated:
            restated += 1
            exp_amount = (exp_amount * RESTATE_FACTOR).quantize(CENT, ROUND_HALF_UP)
            exp_revision = "RESTATED"
        else:
            exp_revision = "ORIGINAL"
        exp_source = "ICEBERG_LATE_ARRIVAL" if r["event_date"] == LATE_DAY else "TERADATA_NATIVE"
        # Allow one cent on restated rows: rounding of the x0.90 depends on
        # Teradata's RoundHalfwayMagUp setting.
        tolerance = CENT if is_restated else Decimal("0")
        if (r["event_count"] != exp_count
                or exp_amount is None
                or abs(r["total_amount"] - exp_amount) > tolerance
                or r["revision"] != exp_revision
                or r["source"] != exp_source):
            mismatches += 1
            print(f"     mismatch {key}: got ({r['event_count']}, {r['total_amount']}, "
                  f"{r['source']}, {r['revision']}) expected ({exp_count}, {exp_amount}, "
                  f"{exp_source}, {exp_revision})")
    check(restated == 3, f"UPDATE applied: {restated} RESTATED rows (expected 3)")
    check(mismatches == 0,
          f"counts and amounts match an independent aggregation of the sources "
          f"({mismatches} mismatches)")

    print()
    if failures:
        print(f"FAILED: {len(failures)} check(s)")
        return 1
    print("All checks passed: Teradata's Iceberg writes are readable by PyIceberg.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
