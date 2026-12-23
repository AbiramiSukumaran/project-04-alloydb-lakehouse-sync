#!/usr/bin/env python3
"""End-to-end verification & latency benchmark across all 3 AlloyDB PostgreSQL 18
lakehouse integration patterns:
  1. Pattern 1 (`bigquery_fdw`)   — live zero-copy pushdown query via BigQuery
  2. Pattern 2 (`alloydb_sync`)   — sub-millisecond local synced mirror read
  3. Pattern 3 (`USING iceberg`)  — Direct streaming scan vs. Columnar Engine
                                    (`Custom Scan (ColumnarScan)`)

Prints a clean table suitable for executive reviews and blog screenshots.

Usage:
  source .env
  python3 scripts/03_verify_part4_end_to_end.py
"""

from __future__ import annotations

import os
import sys
import time
from pathlib import Path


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


def time_query(cur, sql: str) -> tuple[float, list]:
    t0 = time.perf_counter()
    cur.execute(sql)
    rows = cur.fetchall()
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    return elapsed_ms, rows


def main() -> None:
    load_dotenv()
    try:
        import psycopg
        from tabulate import tabulate
    except ImportError as exc:
        sys.exit(f"Missing dependency: {exc}\nRun: pip install -r requirements.txt")

    host = os.environ.get("PGHOST", "127.0.0.1")
    port = int(os.environ.get("PGPORT", "5432"))
    dbname = os.environ.get("ALLOYDB_DATABASE", "postgres")
    user = os.environ.get("ALLOYDB_USER", "postgres")
    password = os.environ.get("ALLOYDB_PASSWORD", "")
    if not password:
        sys.exit("Error: set ALLOYDB_PASSWORD in .env (or `source .env`).")

    results: list[list] = []
    with psycopg.connect(host=host, port=port, dbname=dbname, user=user, password=password, autocommit=True) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT version();")
            pg_ver = cur.fetchone()[0].split(",")[0]
            print(f"==> Connected: {pg_ver}\n")

            # 1. Pattern 1 — bigquery_fdw
            ms_fdw, rows_fdw = time_query(
                cur,
                "SELECT fulfillment_action_tier, COUNT(*) FROM public.ft_vip_fulfillment_risk "
                "GROUP BY fulfillment_action_tier",
            )
            results.append(["1. bigquery_fdw (live view)", "Zero-copy (via BQ)", f"{ms_fdw:.1f} ms", len(rows_fdw), "Real-time"])

            # 2. Pattern 2 — alloydb_sync periodic mirror (local storage)
            ms_sync, rows_sync = time_query(
                cur,
                "SELECT warehouse_id, product_category, available_units "
                "FROM public.warehouse_inventory_mirror WHERE stockout_risk_flag = TRUE",
            )
            results.append(["2a. alloydb_sync (1h mirror)", "Local AlloyDB heap", f"{ms_sync:.1f} ms", len(rows_sync), "Read-only mirror"])

            # 2b. Pattern 2 — alloydb_sync one-time writable queue
            cur.execute(
                "SELECT 1 FROM information_schema.columns "
                "WHERE table_schema = 'public' AND table_name = 'vip_reroute_queue' "
                "AND column_name = 'reroute_status'"
            )
            if cur.fetchone():
                ms_q, rows_q = time_query(
                    cur,
                    "SELECT reroute_status, COUNT(*) FROM public.vip_reroute_queue GROUP BY reroute_status",
                )
            else:
                ms_q, rows_q = time_query(
                    cur,
                    "SELECT 'SYNCED' AS reroute_status, COUNT(*) FROM public.vip_reroute_queue",
                )
            results.append(["2b. alloydb_sync (writable queue)", "Local AlloyDB heap", f"{ms_q:.1f} ms", len(rows_q), "Writable copy"])

            # 3. Pattern 3 — USING iceberg ColumnarScan vs Direct streaming scan
            cur.execute(
                "SELECT relation_name, status FROM g_columnar_relations "
                "WHERE relation_name = 'historical_vip_fulfillment_log_iceberg'"
            )
            col_status = cur.fetchall()
            status_str = col_status[0][1] if col_status else "NOT_POPULATED"

            iceberg_agg_sql = (
                "SELECT region, carrier_id, COUNT(*), ROUND(SUM(refund_amount_usd)::NUMERIC, 2) "
                "FROM public.historical_vip_fulfillment_log_iceberg "
                "WHERE event_date >= DATE '2025-06-01' "
                "GROUP BY region, carrier_id"
            )
            ms_col, rows_col = time_query(cur, iceberg_agg_sql)
            cur.execute(f"EXPLAIN (COSTS OFF) {iceberg_agg_sql}")
            plan_text = "\n".join(r[0] for r in cur.fetchall())
            uses_columnar = "ColumnarScan" in plan_text
            results.append([
                "3. USING iceberg (Columnar Engine)",
                f"status={status_str}",
                f"{ms_col:.1f} ms",
                len(rows_col),
                "ColumnarScan=YES" if uses_columnar else "ColumnarScan=NO",
            ])

            # 4. Unified checkout guard view (OLTP + Sync Mirror + Columnar Iceberg)
            ms_guard, rows_guard = time_query(
                cur,
                "SELECT recommended_action, COUNT(*), ROUND(SUM(cart_total_usd), 2) "
                "FROM public.v_live_vip_checkout_guard GROUP BY recommended_action",
            )
            results.append(["4. Unified Checkout Guard View", "OLTP + Sync + Iceberg", f"{ms_guard:.1f} ms", len(rows_guard), "Part 5 MCP ready"])

            print("=== ALLOYDB POSTGRESQL 18 LAKEHOUSE BENCHMARK SUMMARY ===")
            print(
                tabulate(
                    results,
                    headers=["Pattern / Surface", "Storage / Cache", "Latency", "Result Rows", "Notes"],
                    tablefmt="github",
                )
            )
            print("\n=== EXPLAIN PLAN (USING iceberg aggregation) ===")
            print(plan_text)

            cur.execute("SELECT COUNT(*), COALESCE(SUM(revenue_protected_usd), 0) FROM public.vip_priority_interventions")
            cnt, rev = cur.fetchone()
            print(f"\n==> Logged VIP priority interventions: {cnt} (revenue protected: ${float(rev):,.2f})")


if __name__ == "__main__":
    main()
