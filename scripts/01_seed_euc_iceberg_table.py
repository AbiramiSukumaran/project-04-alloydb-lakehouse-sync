#!/usr/bin/env python3
"""Seeds clean, append-only Apache Iceberg tables into the companion `end-user`
BigLake Iceberg REST Catalog (`auraretail_lakehouse_euc`) using PyIceberg.

Why append-only + `end-user` mode?
  AlloyDB's direct Apache Iceberg access (`USING iceberg`, Preview on PG 18+)
  requires:
    1. BigLake catalog in `end-user` credential mode (empty
       `X-Iceberg-Access-Delegation` header).
    2. Parquet data files with NO Iceberg v2 positional/equality delete files.
    3. Un-migrated schema (no `ALTER TABLE` schema evolution).

Creates / replaces (on initial seed):
  * `<namespace>.carrier_sla_metrics` (16 rows)
  * `<namespace>.historical_vip_fulfillment_log` (5,000 rows)

Pass `--append-demo-rows 250` later to commit a brand-new Iceberg snapshot so
you can test AlloyDB's `google_columnar_engine_refresh(...)` live!

Usage:
  source .env
  python3 scripts/01_seed_euc_iceberg_table.py --data-dir data/generated
  python3 scripts/01_seed_euc_iceberg_table.py --append-demo-rows 250
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import os
import random
import sys
from pathlib import Path

REST_ENDPOINT = "https://biglake.googleapis.com/iceberg/v1/restcatalog"


def load_dotenv() -> None:
    """Loads repo-root .env into os.environ without overwriting explicit exports."""
    env_path = Path(__file__).resolve().parent.parent / ".env"
    if not env_path.is_file():
        return
    for raw in env_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        key, val = line.split("=", 1)
        key, val = key.strip(), val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        if key:
            os.environ.setdefault(key, val)


def load_euc_catalog(project_id: str, catalog_id: str):
    import google.auth
    import google.auth.transport.requests
    from pyiceberg.catalog.rest import RestCatalog

    credentials, detected_project = google.auth.default(
        scopes=["https://www.googleapis.com/auth/cloud-platform"]
    )
    credentials.refresh(google.auth.transport.requests.Request())
    if not credentials.token:
        raise RuntimeError("Failed to obtain Google OAuth2 access token via ADC.")

    resolved_project = project_id or detected_project
    if not resolved_project:
        raise RuntimeError("Set PROJECT_ID in .env or environment.")

    warehouse = f"bl://projects/{resolved_project}/catalogs/{catalog_id}"
    catalog = RestCatalog(
        name=catalog_id,
        uri=REST_ENDPOINT,
        warehouse=warehouse,
        token=credentials.token,
        **{
            "header.x-goog-user-project": resolved_project,
            # Empty string selects end-user credentials mode (required for AlloyDB USING iceberg)
            "header.X-Iceberg-Access-Delegation": "",
            "py-io-impl": "pyiceberg.io.pyarrow.PyArrowFileIO",
        },
    )
    return catalog, resolved_project


def parse_bool(val: str) -> bool:
    return str(val).strip().lower() in ("true", "1", "yes", "t")


def seed_tables(catalog, namespace: str, data_dir: Path, force_recreate: bool) -> None:
    import pyarrow as pa
    from pyiceberg.exceptions import NamespaceAlreadyExistsError, NoSuchTableError
    from pyiceberg.schema import Schema
    from pyiceberg.types import (
        BooleanType,
        DateType,
        DoubleType,
        IntegerType,
        NestedField,
        StringType,
        TimestampType,
    )

    try:
        catalog.create_namespace(namespace)
    except NamespaceAlreadyExistsError:
        pass

    # ------------------------------------------------------------------
    # 1. carrier_sla_metrics (matches AlloyDB DDL types 1-to-1)
    # ------------------------------------------------------------------
    carrier_csv = data_dir / "carrier_sla_metrics_euc.csv"
    if not carrier_csv.is_file():
        sys.exit(f"Missing {carrier_csv}. Run: python3 data/generate_storefront_ops_data.py")

    with carrier_csv.open(encoding="utf-8") as f:
        c_rows = list(csv.DictReader(f))

    carrier_schema = Schema(
        NestedField(1, "carrier_id", StringType(), required=False),
        NestedField(2, "carrier_name", StringType(), required=False),
        NestedField(3, "region", StringType(), required=False),
        NestedField(4, "contract_sla_days", IntegerType(), required=False),
        NestedField(5, "on_time_rate_pct", DoubleType(), required=False),
        NestedField(6, "damage_claim_rate_pct", DoubleType(), required=False),
        NestedField(7, "avg_delay_hours", DoubleType(), required=False),
        NestedField(8, "penalty_tier", StringType(), required=False),
        NestedField(9, "effective_quarter", StringType(), required=False),
        NestedField(10, "last_audited_at", TimestampType(), required=False),
    )

    carrier_pa_schema = pa.schema([
        pa.field("carrier_id", pa.string()),
        pa.field("carrier_name", pa.string()),
        pa.field("region", pa.string()),
        pa.field("contract_sla_days", pa.int32()),
        pa.field("on_time_rate_pct", pa.float64()),
        pa.field("damage_claim_rate_pct", pa.float64()),
        pa.field("avg_delay_hours", pa.float64()),
        pa.field("penalty_tier", pa.string()),
        pa.field("effective_quarter", pa.string()),
        pa.field("last_audited_at", pa.timestamp("us")),
    ])

    carrier_arrow = pa.table(
        {
            "carrier_id": [r["carrier_id"] for r in c_rows],
            "carrier_name": [r["carrier_name"] for r in c_rows],
            "region": [r["region"] for r in c_rows],
            "contract_sla_days": [int(r["contract_sla_days"]) for r in c_rows],
            "on_time_rate_pct": [float(r["on_time_rate_pct"]) for r in c_rows],
            "damage_claim_rate_pct": [float(r["damage_claim_rate_pct"]) for r in c_rows],
            "avg_delay_hours": [float(r["avg_delay_hours"]) for r in c_rows],
            "penalty_tier": [r["penalty_tier"] for r in c_rows],
            "effective_quarter": [r["effective_quarter"] for r in c_rows],
            "last_audited_at": [dt.datetime.strptime(r["last_audited_at"], "%Y-%m-%d %H:%M:%S") for r in c_rows],
        },
        schema=carrier_pa_schema,
    )

    c_ident = (namespace, "carrier_sla_metrics")
    if force_recreate:
        try:
            catalog.drop_table(c_ident)
        except NoSuchTableError:
            pass
    try:
        c_tbl = catalog.load_table(c_ident)
        print(f"    Table `{namespace}.carrier_sla_metrics` already exists; skipping recreate (pass --recreate to replace).")
    except NoSuchTableError:
        c_tbl = catalog.create_table(identifier=c_ident, schema=carrier_schema)
        c_tbl.append(carrier_arrow)
        print(f"    [OK] Created & appended {len(c_rows)} rows -> `{namespace}.carrier_sla_metrics`")

    # ------------------------------------------------------------------
    # 2. historical_vip_fulfillment_log (append-only Parquet for ColumnarScan)
    # ------------------------------------------------------------------
    hist_csv = data_dir / "historical_vip_fulfillment_log.csv"
    if not hist_csv.is_file():
        sys.exit(f"Missing {hist_csv}. Run: python3 data/generate_storefront_ops_data.py")

    with hist_csv.open(encoding="utf-8") as f:
        h_rows = list(csv.DictReader(f))

    hist_schema = Schema(
        NestedField(1, "event_id", StringType(), required=False),
        NestedField(2, "customer_id", StringType(), required=False),
        NestedField(3, "region", StringType(), required=False),
        NestedField(4, "warehouse_id", StringType(), required=False),
        NestedField(5, "carrier_id", StringType(), required=False),
        NestedField(6, "product_category", StringType(), required=False),
        NestedField(7, "order_value_usd", DoubleType(), required=False),
        NestedField(8, "sla_breached", BooleanType(), required=False),
        NestedField(9, "delay_hours", DoubleType(), required=False),
        NestedField(10, "refund_issued", BooleanType(), required=False),
        NestedField(11, "refund_amount_usd", DoubleType(), required=False),
        NestedField(12, "event_date", DateType(), required=False),
        NestedField(13, "event_ts", TimestampType(), required=False),
    )

    hist_pa_schema = pa.schema([
        pa.field("event_id", pa.string()),
        pa.field("customer_id", pa.string()),
        pa.field("region", pa.string()),
        pa.field("warehouse_id", pa.string()),
        pa.field("carrier_id", pa.string()),
        pa.field("product_category", pa.string()),
        pa.field("order_value_usd", pa.float64()),
        pa.field("sla_breached", pa.bool_()),
        pa.field("delay_hours", pa.float64()),
        pa.field("refund_issued", pa.bool_()),
        pa.field("refund_amount_usd", pa.float64()),
        pa.field("event_date", pa.date32()),
        pa.field("event_ts", pa.timestamp("us")),
    ])

    hist_arrow = pa.table(
        {
            "event_id": [r["event_id"] for r in h_rows],
            "customer_id": [r["customer_id"] for r in h_rows],
            "region": [r["region"] for r in h_rows],
            "warehouse_id": [r["warehouse_id"] for r in h_rows],
            "carrier_id": [r["carrier_id"] for r in h_rows],
            "product_category": [r["product_category"] for r in h_rows],
            "order_value_usd": [float(r["order_value_usd"]) for r in h_rows],
            "sla_breached": [parse_bool(r["sla_breached"]) for r in h_rows],
            "delay_hours": [float(r["delay_hours"]) for r in h_rows],
            "refund_issued": [parse_bool(r["refund_issued"]) for r in h_rows],
            "refund_amount_usd": [float(r["refund_amount_usd"]) for r in h_rows],
            "event_date": [dt.date.fromisoformat(r["event_date"]) for r in h_rows],
            "event_ts": [dt.datetime.strptime(r["event_ts"], "%Y-%m-%d %H:%M:%S") for r in h_rows],
        },
        schema=hist_pa_schema,
    )

    h_ident = (namespace, "historical_vip_fulfillment_log")
    if force_recreate:
        try:
            catalog.drop_table(h_ident)
        except NoSuchTableError:
            pass
    try:
        h_tbl = catalog.load_table(h_ident)
        print(f"    Table `{namespace}.historical_vip_fulfillment_log` already exists; skipping recreate (pass --recreate to replace).")
    except NoSuchTableError:
        h_tbl = catalog.create_table(identifier=h_ident, schema=hist_schema)
        h_tbl.append(hist_arrow)
        print(f"    [OK] Created & appended {len(h_rows):,} rows -> `{namespace}.historical_vip_fulfillment_log`")


def append_demo_snapshot(catalog, namespace: str, count: int) -> None:
    """Appends synthetic rows as a new snapshot to test `google_columnar_engine_refresh`."""
    import pyarrow as pa

    tbl = catalog.load_table((namespace, "historical_vip_fulfillment_log"))
    rng = random.Random()
    now = dt.datetime.now(dt.timezone.utc).replace(tzinfo=None, microsecond=0)
    tag = now.strftime("%H%M%S")
    batch = pa.table(
        {
            "event_id": [f"HFL-LIVE-{tag}-{i:04d}" for i in range(1, count + 1)],
            "customer_id": [f"CUST-{rng.randint(1, 48):06d}" for _ in range(count)],
            "region": ["Europe" if i % 2 == 0 else "APAC" for i in range(count)],
            "warehouse_id": ["WH-EU-FRA" if i % 2 == 0 else "WH-APAC-SIN" for i in range(count)],
            "carrier_id": ["CAR-EUROFAST" if i % 2 == 0 else "CAR-APACX" for i in range(count)],
            "product_category": ["Electronics" for _ in range(count)],
            "order_value_usd": [round(rng.uniform(800.0, 2900.0), 2) for _ in range(count)],
            "sla_breached": [True for _ in range(count)],
            "delay_hours": [round(rng.uniform(24.0, 48.0), 1) for _ in range(count)],
            "refund_issued": [True for _ in range(count)],
            "refund_amount_usd": [round(rng.uniform(250.0, 950.0), 2) for _ in range(count)],
            "event_date": [now.date() for _ in range(count)],
            "event_ts": [now for _ in range(count)],
        },
        schema=pa.schema([
            pa.field("event_id", pa.string()),
            pa.field("customer_id", pa.string()),
            pa.field("region", pa.string()),
            pa.field("warehouse_id", pa.string()),
            pa.field("carrier_id", pa.string()),
            pa.field("product_category", pa.string()),
            pa.field("order_value_usd", pa.float64()),
            pa.field("sla_breached", pa.bool_()),
            pa.field("delay_hours", pa.float64()),
            pa.field("refund_issued", pa.bool_()),
            pa.field("refund_amount_usd", pa.float64()),
            pa.field("event_date", pa.date32()),
            pa.field("event_ts", pa.timestamp("us")),
        ]),
    )
    tbl.append(batch)
    print(f"[OK] Appended {count} new snapshot rows to `{namespace}.historical_vip_fulfillment_log`.")
    print("     Next in AlloyDB run:")
    print("       SELECT google_columnar_engine_refresh('historical_vip_fulfillment_log_iceberg');")


def main() -> None:
    load_dotenv()
    parser = argparse.ArgumentParser(description="Seed clean append-only Iceberg tables for AlloyDB USING iceberg.")
    parser.add_argument("--data-dir", default="data/generated", help="Directory containing generated CSVs")
    parser.add_argument("--recreate", action="store_true", help="Drop & recreate existing tables cleanly")
    parser.add_argument(
        "--append-demo-rows",
        type=int,
        default=0,
        help="Optional: append N new rows as a live snapshot to test google_columnar_engine_refresh()",
    )
    args = parser.parse_args()

    project_id = os.environ.get("PROJECT_ID", "")
    catalog_id = os.environ.get("EUC_LAKEHOUSE_CATALOG_ID", "auraretail_lakehouse_euc")
    namespace = os.environ.get("ICEBERG_NAMESPACE", "fulfillment")

    if not project_id or project_id == "your-gcp-project-id":
        sys.exit("Error: export PROJECT_ID (or `source .env`) before running.")

    print(f"==> Connecting PyIceberg (end-user mode) to catalog '{catalog_id}'...")
    catalog, resolved_project = load_euc_catalog(project_id, catalog_id)

    if args.append_demo_rows > 0:
        append_demo_snapshot(catalog, namespace, args.append_demo_rows)
    else:
        seed_tables(catalog, namespace, Path(args.data_dir), args.recreate)
        print(
            "\n    AlloyDB USING iceberg URIs (note `databases/` segment):\n"
            f"      - bl://projects/{resolved_project}/catalogs/{catalog_id}/databases/{namespace}/tables/carrier_sla_metrics\n"
            f"      - bl://projects/{resolved_project}/catalogs/{catalog_id}/databases/{namespace}/tables/historical_vip_fulfillment_log"
        )


if __name__ == "__main__":
    main()
