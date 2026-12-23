#!/usr/bin/env python3
"""Renders and (optionally) executes Project 4's PostgreSQL 18 SQL suite against
AlloyDB via `psycopg` (e.g., over AlloyDB Auth Proxy on 127.0.0.1:5432).

Features:
  * `--render-only` writes gitignored `sql/rendered/01..05.sql` with all
    `{{PLACEHOLDER}}` tokens replaced from `.env` — ideal for pasting straight
    into **AlloyDB Studio UI** without running AlloyDB Auth Proxy!
  * Full execution mode runs in `autocommit=True` so
    `CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;` runs in its own
    committed transaction (per official AlloyDB docs), loads full CSVs from
    `data/generated/` via COPY, polls `alloydb_sync.job_status` until sync jobs
    complete, extends the writable `public.vip_reroute_queue`, and executes
    Patterns 1, 2, 3 + Part 5 views & live VIP cart rescue.

Usage:
  source .env
  python3 scripts/02_run_sql_suite.py --render-only
  python3 scripts/02_run_sql_suite.py
"""

from __future__ import annotations

import argparse
import csv
import os
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SQL_DIR = ROOT / "sql"
RENDERED_DIR = SQL_DIR / "rendered"

SQL_FILES = [
    "01_setup_operational_storefront.sql",
    "02_pattern1_bigquery_fdw.sql",
    "03_pattern2_alloydb_sync.sql",
    "04_pattern3_direct_iceberg_tam.sql",
    "05_part5_agent_ready_views.sql",
    "06_verify_part4_end_to_end.sql",
]


def load_dotenv() -> None:
    """Loads repo-root .env into os.environ without overwriting explicit exports."""
    env_path = ROOT / ".env"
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


def load_substitutions() -> dict[str, str]:
    project_id = os.environ.get("PROJECT_ID", "")
    if not project_id or project_id == "your-gcp-project-id":
        sys.exit("Error: export PROJECT_ID (or `source .env`) before running.")
    return {
        "{{PROJECT_ID}}": project_id,
        "{{BQ_DATASET}}": os.environ.get("BQ_DATASET", "auraretail_ds"),
        "{{LAKEHOUSE_CATALOG_ID}}": os.environ.get("LAKEHOUSE_CATALOG_ID", "auraretail_lakehouse"),
        "{{EUC_LAKEHOUSE_CATALOG_ID}}": os.environ.get("EUC_LAKEHOUSE_CATALOG_ID", "auraretail_lakehouse_euc"),
        "{{ICEBERG_NAMESPACE}}": os.environ.get("ICEBERG_NAMESPACE", "fulfillment"),
        "{{ALLOYDB_USER}}": os.environ.get("ALLOYDB_USER", "postgres"),
    }


def render_sql_files(subs: dict[str, str]) -> dict[str, str]:
    RENDERED_DIR.mkdir(parents=True, exist_ok=True)
    rendered: dict[str, str] = {}
    for fname in SQL_FILES:
        raw = (SQL_DIR / fname).read_text(encoding="utf-8")
        for token, val in subs.items():
            raw = raw.replace(token, val)
        (RENDERED_DIR / fname).write_text(raw, encoding="utf-8")
        rendered[fname] = raw
    return rendered


def split_statements(sql_text: str) -> list[str]:
    """Splits PostgreSQL SQL text respecting `$$` dollar-quoted blocks & `--` comments."""
    stmts: list[str] = []
    buf: list[str] = []
    in_dollar = False
    in_single = False
    i = 0
    n = len(sql_text)
    while i < n:
        ch = sql_text[i]
        nxt = sql_text[i + 1] if i + 1 < n else ""
        if not in_single and not in_dollar and ch == "-" and nxt == "-":
            end = sql_text.find("\n", i)
            buf.append("\n")
            i = n if end == -1 else end + 1
            continue
        if not in_single and ch == "$" and nxt == "$":
            in_dollar = not in_dollar
            buf.append("$$")
            i += 2
            continue
        if not in_dollar and ch == "'":
            in_single = not in_single
            buf.append(ch)
            i += 1
            continue
        if not in_single and not in_dollar and ch == ";":
            stmt = "".join(buf).strip()
            if stmt:
                stmts.append(stmt)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        stmts.append(tail)
    return stmts


def run_statements(conn, label: str, sql_text: str) -> None:
    print(f"\n==================== {label} ====================")
    for stmt in split_statements(sql_text):
        preview = " ".join(stmt.split())[:88]
        print(f"--> {preview}...")
        with conn.cursor() as cur:
            cur.execute(stmt)
            if cur.description:
                cols = [d.name for d in cur.description]
                rows = cur.fetchall()
                print(f"    ({len(rows)} row(s)) columns={cols}")
                for row in rows[:8]:
                    print(f"      {row}")


def load_csvs_if_present(conn, data_dir: Path) -> None:
    cust_csv = data_dir / "storefront_customers.csv"
    cart_csv = data_dir / "live_checkout_carts.csv"
    if not cust_csv.is_file() or not cart_csv.is_file():
        print("    CSV files not found in data/generated/; keeping minimal inline seed rows.")
        return

    with conn.cursor() as cur, cust_csv.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            cur.execute(
                """
                INSERT INTO public.storefront_customers
                  (customer_id, full_name, contact_email, cust_tier_cd, home_region, vip_concierge_enabled, lifetime_value_usd)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                ON CONFLICT (customer_id) DO NOTHING
                """,
                (
                    r["customer_id"],
                    r["full_name"],
                    r["contact_email"],
                    int(r["cust_tier_cd"]),
                    r["home_region"],
                    r["vip_concierge_enabled"].lower() == "true",
                    r["lifetime_value_usd"],
                ),
            )
    with conn.cursor() as cur, cart_csv.open(encoding="utf-8") as f:
        for r in csv.DictReader(f):
            cur.execute(
                """
                INSERT INTO public.live_checkout_carts
                  (cart_id, customer_id, region, assigned_warehouse_id, fallback_warehouse_id,
                   assigned_carrier_id, fallback_carrier_id, product_category, item_qty,
                   cart_total_usd, shipping_method, cart_status, created_at)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                ON CONFLICT (cart_id) DO NOTHING
                """,
                (
                    r["cart_id"],
                    r["customer_id"],
                    r["region"],
                    r["assigned_warehouse_id"],
                    r["fallback_warehouse_id"],
                    r["assigned_carrier_id"],
                    r["fallback_carrier_id"],
                    r["product_category"],
                    int(r["item_qty"]),
                    r["cart_total_usd"],
                    r["shipping_method"],
                    r["cart_status"],
                    r["created_at"],
                ),
            )
    print("    [OK] Upserted full CSV datasets into public.storefront_customers & public.live_checkout_carts.")


def wait_for_sync_jobs(conn, timeout_sec: int = 180) -> None:
    print(f"\n==> Polling alloydb_sync.job_status (timeout={timeout_sec}s)...")
    with conn.cursor() as cur:
        cur.execute("SELECT import_id, status FROM alloydb_sync.job_status")
        initial_failed = {
            r[0] for r in cur.fetchall() if str(r[1]).upper() in ("FAILED", "ERROR")
        }
    deadline = time.monotonic() + timeout_sec
    while time.monotonic() < deadline:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT import_id, status, records_processed, total_records, error_message "
                "FROM alloydb_sync.job_status"
            )
            rows = cur.fetchall()
        active = [r for r in rows if str(r[1]).upper() in ("QUEUED", "RUNNING", "PENDING")]
        new_failed = [
            r for r in rows
            if str(r[1]).upper() in ("FAILED", "ERROR") and r[0] not in initial_failed
        ]
        if new_failed:
            raise RuntimeError(f"alloydb_sync job(s) failed: {new_failed}")
        if rows and not active:
            print(f"    [OK] All {len(rows)} sync job(s) finished!")
            for r in rows[:6]:
                print(f"      job={r[0]} status={r[1]} processed={r[2]}/{r[3]}")
            return
        print(f"    Waiting... ({len(active)} active job(s))")
        time.sleep(5)
    raise TimeoutError("Timed out waiting for alloydb_sync jobs to finish; check alloydb_sync.job_status manually.")


def main() -> None:
    load_dotenv()
    parser = argparse.ArgumentParser(description="Render or execute Project 4 SQL files against AlloyDB PG 18.")
    parser.add_argument(
        "--render-only",
        action="store_true",
        help="Write rendered SQL files into sql/rendered/ (for AlloyDB Studio UI) without connecting.",
    )
    parser.add_argument("--data-dir", default="data/generated", help="Path to generated CSV files")
    parser.add_argument("--sync-timeout", type=int, default=180, help="Seconds to poll alloydb_sync.job_status")
    args = parser.parse_args()

    subs = load_substitutions()
    rendered = render_sql_files(subs)
    print(f"==> Rendered {len(rendered)} SQL files into {RENDERED_DIR}/ (gitignored).")
    if args.render_only:
        print("    Copy-paste sql/rendered/01..06.sql directly into AlloyDB Studio UI.")
        return

    try:
        import psycopg
    except ImportError as exc:
        sys.exit(f"Missing psycopg: {exc}\nRun: pip install -r requirements.txt")

    host = os.environ.get("PGHOST", "127.0.0.1")
    port = int(os.environ.get("PGPORT", "5432"))
    dbname = os.environ.get("ALLOYDB_DATABASE", "postgres")
    user = os.environ.get("ALLOYDB_USER", "postgres")
    password = os.environ.get("ALLOYDB_PASSWORD", "")
    if not password:
        sys.exit("Error: set ALLOYDB_PASSWORD in .env before executing.")

    print(f"==> Connecting to AlloyDB at {host}:{port}/{dbname} as '{user}' (autocommit=True)...")
    with psycopg.connect(host=host, port=port, dbname=dbname, user=user, password=password, autocommit=True) as conn:
        run_statements(conn, "01 Operational Storefront DDL", rendered["01_setup_operational_storefront.sql"])
        load_csvs_if_present(conn, ROOT / args.data_dir)
        run_statements(conn, "02 Pattern 1: bigquery_fdw", rendered["02_pattern1_bigquery_fdw.sql"])
        run_statements(conn, "03 Pattern 2: alloydb_sync", rendered["03_pattern2_alloydb_sync.sql"])
        wait_for_sync_jobs(conn, timeout_sec=args.sync_timeout)

        # Demonstrate writability of one-time imported public.vip_reroute_queue
        run_statements(
            conn,
            "03b Writable Queue Operational Update",
            """
            ALTER TABLE public.vip_reroute_queue
              ADD COLUMN IF NOT EXISTS reroute_status TEXT DEFAULT 'PENDING',
              ADD COLUMN IF NOT EXISTS upgraded_carrier_id TEXT,
              ADD COLUMN IF NOT EXISTS assigned_agent TEXT,
              ADD COLUMN IF NOT EXISTS updated_in_alloydb_at TIMESTAMPTZ;
            UPDATE public.vip_reroute_queue
            SET
              reroute_status = 'AUTO_ESCALATED',
              upgraded_carrier_id = 'CAR-SKYLINE',
              assigned_agent = 'concierge-eu-apac-bot',
              updated_in_alloydb_at = NOW()
            WHERE fulfillment_action_tier = 'CRITICAL_REROUTE_AND_RESTOCK'
              AND reroute_status = 'PENDING';
            SELECT reroute_status, COUNT(*) AS orders
            FROM public.vip_reroute_queue
            GROUP BY reroute_status
            ORDER BY orders DESC;
            """,
        )

        run_statements(conn, "04 Pattern 3: USING iceberg + Columnar Engine", rendered["04_pattern3_direct_iceberg_tam.sql"])
        run_statements(conn, "05 Unified View & Part 5 Agent Function", rendered["05_part5_agent_ready_views.sql"])
        run_statements(conn, "06 End-to-End Verification & Latency Benchmark", rendered["06_verify_part4_end_to_end.sql"])

    print("\n==> Project 4 SQL suite completed successfully!")


if __name__ == "__main__":
    main()
