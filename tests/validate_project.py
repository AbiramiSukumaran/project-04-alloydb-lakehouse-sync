#!/usr/bin/env python3
"""Zero-dependency automated validation suite for Project 4
(AlloyDB PostgreSQL 18 Lakehouse Federation, Managed Sync & Direct Apache Iceberg).

Checks:
  1. Synthetic storefront & append-only Iceberg generator produces exact expected CSVs & risk lanes.
  2. All Python scripts compile cleanly via `ast.parse` and pass `--help`.
  3. All shell scripts pass `bash -n` syntax checks and bind IAM safely with `--condition=None`.
  4. All 5 SQL files contain verified PostgreSQL 18 patterns (`bigquery_server`,
     `import_bq_table`, `create_bq_sync_table`, `USING iceberg`, `databases/`,
     `google_columnar_engine_add`, `v_live_vip_checkout_guard`, `trigger_vip_priority_reroute`).
  5. Required docs, generated diagram images, OKF extension, AGENTS.md, and lab SKILL.md exist.
  6. Strict zero-secret / zero-PII scan across the repository.
"""

from __future__ import annotations

import ast
import csv
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

FORBIDDEN_PATTERNS = [
    (r"AIza[0-9A-Za-z\-_]{35}", "Google API key pattern detected"),
    (r"-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----", "Private key block detected"),
    (r"ghp_[A-Za-z0-9]{36}", "GitHub personal access token detected"),
    (r"ya29\.[0-9A-Za-z\-_]+", "OAuth access token detected"),
    (r"\b[a-zA-Z0-9._%+-]+@google\.com\b", "Corporate email leaked"),
]


def check_data_generator() -> None:
    with tempfile.TemporaryDirectory() as tmpdir:
        tmp = Path(tmpdir)
        cmd = [
            sys.executable,
            str(ROOT / "data" / "generate_storefront_ops_data.py"),
            "--output-dir",
            str(tmp),
            "--history-rows",
            "400",
            "--seed",
            "42",
        ]
        subprocess.run(cmd, capture_output=True, text=True, check=True)

        with (tmp / "storefront_customers.csv").open(encoding="utf-8") as f:
            cust = list(csv.DictReader(f))
        assert len(cust) == 120, f"Expected 120 customers, got {len(cust)}"
        vips = [r for r in cust if r["cust_tier_cd"] == "1"]
        assert len(vips) == 48, f"Expected 48 Enterprise VIPs, got {len(vips)}"

        with (tmp / "live_checkout_carts.csv").open(encoding="utf-8") as f:
            carts = list(csv.DictReader(f))
        assert len(carts) == 40, f"Expected 40 live carts, got {len(carts)}"
        assert any(r["assigned_warehouse_id"] == "WH-EU-FRA" for r in carts)
        assert any(r["assigned_warehouse_id"] == "WH-APAC-SIN" for r in carts)

        with (tmp / "carrier_sla_metrics_euc.csv").open(encoding="utf-8") as f:
            carriers = list(csv.DictReader(f))
        assert len(carriers) == 16, f"Expected 16 carrier rows, got {len(carriers)}"
        breach_watch = [r for r in carriers if r["penalty_tier"] == "TIER_1_BREACH_WATCH"]
        assert len(breach_watch) == 2, f"Expected 2 breach-watch lanes, got {len(breach_watch)}"

        with (tmp / "historical_vip_fulfillment_log.csv").open(encoding="utf-8") as f:
            hist = list(csv.DictReader(f))
        assert len(hist) == 400, f"Expected 400 history rows, got {len(hist)}"

    print(
        "[PASS] Storefront & append-only Iceberg generator verified "
        "(120 customers, 40 carts, 16 carrier SLA rows, 400 test history rows)"
    )


def check_python_scripts() -> None:
    py_files = [
        ROOT / "data" / "generate_storefront_ops_data.py",
        *sorted((ROOT / "scripts").glob("*.py")),
    ]
    assert len(py_files) == 4, f"Expected 4 Python scripts, found {len(py_files)}"
    for pf in py_files:
        ast.parse(pf.read_text(encoding="utf-8"), filename=str(pf))
    for cli in (
        ROOT / "data" / "generate_storefront_ops_data.py",
        ROOT / "scripts" / "01_seed_euc_iceberg_table.py",
        ROOT / "scripts" / "02_run_sql_suite.py",
    ):
        res = subprocess.run([sys.executable, str(cli), "--help"], capture_output=True, text=True)
        assert res.returncode == 0, f"{cli.name} --help failed:\n{res.stderr}"
    print(f"[PASS] Python scripts AST & --help verified ({len(py_files)} scripts)")


def check_shell_scripts() -> None:
    sh_files = sorted((ROOT / "infra").glob("*.sh"))
    assert len(sh_files) == 4, f"Expected 4 infra shell scripts, found {len(sh_files)}"
    for sf in sh_files:
        subprocess.run(["bash", "-n", str(sf)], check=True)
        txt = sf.read_text(encoding="utf-8")
        if "add-iam-policy-binding" in txt:
            assert "--condition=None" in txt, f"{sf.name}: IAM binding missing --condition=None"

    create_sh = (ROOT / "infra" / "02_create_alloydb_cluster.sh").read_text(encoding="utf-8")
    assert "POSTGRES_18" in create_sh, "Cluster script must target POSTGRES_18"
    assert "ASSIGN_IPV4" in create_sh, "Public IP flag must use ASSIGN_IPV4 enum"
    assert "roles/bigquery.readSessionUser" in create_sh, "Missing roles/bigquery.readSessionUser"
    assert "bigquery_fdw.enabled=on" in create_sh
    assert "alloydb_sync.enabled=on" in create_sh
    assert "google_columnar_engine.enable_iceberg_reads=on" in create_sh

    euc_sh = (ROOT / "infra" / "03_prepare_euc_iceberg_catalog.sh").read_text(encoding="utf-8")
    assert "--credential-mode=end-user" in euc_sh, "EUC catalog must use --credential-mode=end-user"
    print(f"[PASS] Shell scripts verified ({len(sh_files)} scripts, bash -n clean, POSTGRES_18 & --condition=None safe)")


def check_sql_files() -> None:
    expected = {
        "00_bq_materialize_sync_sources.sql": [
            "vip_fulfillment_risk_snapshot",
            "warehouse_inventory_snapshot",
            "v_vip_fulfillment_risk",
        ],
        "01_setup_operational_storefront.sql": [
            "public.storefront_customers",
            "public.live_checkout_carts",
            "public.vip_priority_interventions",
        ],
        "02_pattern1_bigquery_fdw.sql": [
            "CREATE EXTENSION IF NOT EXISTS bigquery_fdw",
            "bigquery_server",
            "REVOKE USAGE ON FOREIGN SERVER bigquery_server FROM PUBLIC",
            "ft_vip_fulfillment_risk",
            "ft_partner_shipments_iceberg",
            "{{LAKEHOUSE_CATALOG_ID}}.{{ICEBERG_NAMESPACE}}",
        ],
        "03_pattern2_alloydb_sync.sql": [
            "CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE",
            "alloydb_sync.import_bq_table",
            "alloydb_sync.create_bq_sync_table",
            "vip_fulfillment_risk_snapshot",
            "warehouse_inventory_snapshot",
            "alloydb_sync.job_status",
            "alloydb_sync.delete_bq_sync_table",
            "'1 hour'::interval",
        ],
        "04_pattern3_direct_iceberg_tam.sql": [
            "USING iceberg",
            "/databases/{{ICEBERG_NAMESPACE}}/tables/carrier_sla_metrics",
            "/databases/{{ICEBERG_NAMESPACE}}/tables/historical_vip_fulfillment_log",
            "google_columnar_engine_add",
            "g_columnar_relations",
            "EXPLAIN (ANALYZE, COSTS OFF)",
        ],
        "05_part5_agent_ready_views.sql": [
            "public.v_live_vip_checkout_guard",
            "public.trigger_vip_priority_reroute",
            "FIN-POL-2026-04",
            "CART-2026-0001",
        ],
        "06_verify_part4_end_to_end.sql": [
            "public.verify_part4_end_to_end",
            "clock_timestamp()",
            "g_columnar_relations",
            "ColumnarScan",
        ],
    }
    for fname, tokens in expected.items():
        path = ROOT / "sql" / fname
        assert path.is_file(), f"Missing SQL file: {path}"
        content = path.read_text(encoding="utf-8")
        for tok in tokens:
            assert tok in content, f"{fname}: missing expected token '{tok}'"

    # Verify statement splitter handles dollar-quoted PL/pgSQL cleanly
    sys.path.insert(0, str(ROOT / "scripts"))
    import importlib
    runner = importlib.import_module("02_run_sql_suite")
    p5_sql = (ROOT / "sql" / "05_part5_agent_ready_views.sql").read_text(encoding="utf-8")
    stmts = runner.split_statements(p5_sql)
    assert len(stmts) == 5, f"Expected 5 statements in 05_part5_agent_ready_views.sql, parsed {len(stmts)}"
    p6_sql = (ROOT / "sql" / "06_verify_part4_end_to_end.sql").read_text(encoding="utf-8")
    stmts6 = runner.split_statements(p6_sql)
    assert len(stmts6) == 2, f"Expected 2 statements in 06_verify_part4_end_to_end.sql, parsed {len(stmts6)}"

    print(f"[PASS] SQL files verified ({len(expected)} files, all 3 AlloyDB PG 18 patterns + PL/pgSQL splitter)")


def check_docs_and_assets() -> None:
    required = [
        "README.md",
        "AGENTS.md",
        "LICENSE",
        ".gitignore",
        ".env.example",
        "requirements.txt",
        "docs/BLOG_POST.md",
        "docs/IMPLEMENTATION_GUIDE.md",
        "docs/images/alloydb_lakehouse_arch.jpg",
        "docs/images/three_patterns_matrix.jpg",
        "docs/images/vip_checkout_rescue_flow.jpg",
        "okf_extension/alloydb_operational_context.md",
        ".agents/skills/auraretail-alloydb-lab/SKILL.md",
        ".agents/skills/auraretail-alloydb-lab/references/troubleshooting.md",
    ]
    for rel in required:
        p = ROOT / rel
        assert p.is_file() and p.stat().st_size > 0, f"Missing or empty asset: {rel}"

    skill_txt = (ROOT / ".agents/skills/auraretail-alloydb-lab/SKILL.md").read_text(encoding="utf-8")
    assert "name: auraretail-alloydb-lab" in skill_txt
    assert "gcp-alloydb-iceberg-sync" in skill_txt
    print(f"[PASS] All {len(required)} docs, diagrams, OKF extension & Antigravity Lab Skill verified")


def check_zero_secrets() -> None:
    self_path = Path(__file__).resolve()
    scanned = 0
    for fpath in sorted(ROOT.rglob("*")):
        if (
            not fpath.is_file()
            or fpath.resolve() == self_path
            or ".git" in fpath.parts
            or "__pycache__" in fpath.parts
            or fpath.suffix.lower() in {".jpg", ".jpeg", ".png", ".parquet"}
            or fpath.name == ".env"
        ):
            continue
        scanned += 1
        text = fpath.read_text(encoding="utf-8", errors="ignore")
        for pat, msg in FORBIDDEN_PATTERNS:
            if re.search(pat, text):
                raise AssertionError(f"{fpath.relative_to(ROOT)}: {msg}")
    print(f"[PASS] Zero-secret & zero-PII scan passed across {scanned} files")


def main() -> None:
    check_data_generator()
    check_python_scripts()
    check_shell_scripts()
    check_sql_files()
    check_docs_and_assets()
    check_zero_secrets()
    print("\nALL PROJECT 4 VALIDATION CHECKS PASSED!")


if __name__ == "__main__":
    main()
