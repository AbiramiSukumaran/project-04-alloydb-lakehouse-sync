# Project 4: AlloyDB PostgreSQL 18 Lakehouse Federation, Managed Sync & Direct Apache Iceberg

> **Part 4 of the 5-Part Enterprise Agentic Data Science Series on Google Cloud**
>
> **Series Arc:**
> [Part 1: Gemini Data Science Agent](https://github.com/AbiramiSukumaran/project-01-data-science-agent) → [Part 2: Knowledge Catalog & Context Sets](https://github.com/AbiramiSukumaran/project-02-knowledge-catalog-semantics) → [Part 3: Borderless Lakehouse (Iceberg)](https://github.com/AbiramiSukumaran/project-03-borderless-lakehouse) → **Part 4: AlloyDB Lakehouse Federation & Sync (This Repo)** → Part 5: ADK + MCP Toolbox (Java) Multi-Agent Research Graph

![AuraRetail Part 4 Architecture](docs/images/alloydb_lakehouse_arch.jpg)

## Business Overview

In **Part 3**, Supply Chain, Finance, and Data Science unified on a single live Apache Iceberg lakehouse and diagnosed the root cause of VIP churn: stockouts at **`WH-EU-FRA`** and **`WH-APAC-SIN`**, plus chronic SLA breaches on **`CAR-EUROFAST`** and **`CAR-APACX`**.

But diagnosing risk in a warehouse doesn't stop an Enterprise VIP customer from clicking **Place Order** on a doomed shipment *right now*.

In **Part 4**, AuraRetail bridges **analytics → live operational action** inside **AlloyDB for PostgreSQL 18 (`auraretail-pg18-cluster`)**—answering:

> *"How does a live transactional checkout and customer-support database read open Apache Iceberg and BigQuery intelligence in real time—with zero brittle ETL pipelines—to prevent stockouts, auto-reroute VIP orders, and track support interventions in milliseconds?"*

### All Three AlloyDB PostgreSQL 18 Patterns — Side by Side

![Choosing Your AlloyDB PostgreSQL 18 Lakehouse Integration Pattern](docs/images/three_patterns_matrix.jpg)

| # | Pattern | Mechanism | Reads From | Freshness & Mode | Why We Use It in AuraRetail |
|---|---|---|---|---|---|
| **1** | **Live Lakehouse Federation** | `bigquery_fdw` (`bigquery_server`) | Part 3's `auraretail_ds.v_vip_fulfillment_risk` & 4-part `auraretail_lakehouse.fulfillment.partner_shipments` (`vended-credentials`) | **Real-time**, read-only, pushdown to BigQuery | Supports `vended-credentials` catalogs, governed BigQuery views, and schema-evolved Iceberg tables (`priority_reroute_eligible`, `restock_eta_days`) in place. |
| **2** | **Managed Table Sync** | `alloydb_sync` *(PG 18 only)* | Materialized 3-part BQ tables (`vip_fulfillment_risk_snapshot` & `warehouse_inventory_snapshot`) | **One-time writable copy** (`import_bq_table`) + **1-hour periodic mirror** (`create_bq_sync_table`) | Gives checkout sub-millisecond local reads on `warehouse_inventory_mirror` and lets support agents **update** live statuses in writable `vip_reroute_queue`. |
| **3** | **Direct Apache Iceberg TAM** | `USING iceberg` + Columnar Engine *(Preview, PG 18+)* | Companion `end-user` BigLake catalog `auraretail_lakehouse_euc` (`bl://.../databases/fulfillment/tables/...`) | **Direct scan** (latest snapshot) + **in-memory `ColumnarScan`** (`google_columnar_engine_add`) | Direct Parquet reads from GCS without routing through BigQuery; sub-second in-memory analytical scans over append-only historical Iceberg data. |

> **Why a companion `end-user` BigLake catalog & 3-part BigQuery serving tables?** As verified live on AlloyDB PostgreSQL 18: (1) `USING iceberg` (Preview) supports **`end-user` credential mode** only and un-migrated Parquet schemas without v2 delete files, and (2) `alloydb_sync` streams via the BigQuery Storage Read API (rejecting logical views) and parses strictly 3-part `project.dataset.table` identifiers (rejecting 4-part `project.catalog.namespace.table` strings). Running all three patterns together gives the exact production decision matrix!

![Live VIP Checkout Rescue: Before vs After](docs/images/vip_checkout_rescue_flow.jpg)

---

## Repository Structure

```text
project-04-alloydb-lakehouse-sync/
├── .agents/skills/auraretail-alloydb-lab/     # Interactive guided lab skill + troubleshooting reference
├── data/
│   └── generate_storefront_ops_data.py        # Zero-dependency generator for live carts, customers & EUC Iceberg logs
├── infra/
│   ├── 01_enable_apis_and_psa.sh              # APIs, Private Services Access (VPC peering) & user IAM (--condition=None)
│   ├── 02_create_alloydb_cluster.sh           # Creates PG 18 cluster + primary instance (all flags set) + cluster SA IAM
│   ├── 03_prepare_euc_iceberg_catalog.sh      # Creates `end-user` BigLake catalog, seeds Iceberg + BQ sync tables
│   └── 99_cleanup.sh                          # Safe teardown of Part 4 resources (preserves Parts 1–3!)
├── sql/
│   ├── 00_bq_materialize_sync_sources.sql     # BigQuery pre-step: 3-part native serving tables for alloydb_sync
│   ├── 01_setup_operational_storefront.sql    # Live OLTP tables: storefront_customers, live_checkout_carts, interventions
│   ├── 02_pattern1_bigquery_fdw.sql           # Pattern 1: bigquery_server, least-privilege FDW & live checkout join
│   ├── 03_pattern2_alloydb_sync.sql           # Pattern 2: import_bq_table (writable) + create_bq_sync_table (1h mirror)
│   ├── 04_pattern3_direct_iceberg_tam.sql     # Pattern 3: USING iceberg + Columnar Engine (Custom Scan / ColumnarScan)
│   ├── 05_part5_agent_ready_views.sql         # Unified views + transactional `trigger_vip_priority_reroute()` for Part 5
│   └── 06_verify_part4_end_to_end.sql         # Pure-SQL end-to-end verification & latency benchmark (zero proxy!)
├── scripts/
│   ├── 01_seed_euc_iceberg_table.py           # PyIceberg client (`end-user` mode) seeding append-only Parquet Iceberg tables
│   ├── 02_run_sql_suite.py                    # Renders SQL 01–06 for AlloyDB Studio UI (or runs via psycopg + Auth Proxy)
│   └── 03_verify_part4_end_to_end.py          # Optional CLI benchmark (only needed if using AlloyDB Auth Proxy)
├── okf_extension/
│   └── alloydb_operational_context.md         # OKF v0.2 context extension documenting live AlloyDB operational tables/views
├── docs/
│   ├── IMPLEMENTATION_GUIDE.md                # Step-by-step runbook (AlloyDB Studio UI + optional Auth Proxy CLI)
│   ├── BLOG_POST.md                           # Full publication-ready technical blog post
│   └── images/                                # Architecture, 3-pattern decision matrix & VIP rescue diagrams
└── tests/
    └── validate_project.py                    # Zero-dependency checks (data, AST, bash -n, SQL, docs, zero-secret scan)
```

---

## Quickstart (Builds on Parts 1–3 in Multi-Region `US`)

```bash
cp .env.example .env
# Edit .env with PROJECT_ID, GCS_LAKEHOUSE_BUCKET, strong ALLOYDB_PASSWORD, and PRINCIPAL_EMAIL
# Optional: set ALLOYDB_SUBSCRIPTION_TYPE="TRIAL" and ALLOYDB_CPU_COUNT="8" for a 30-day free trial cluster

# 1. Enable APIs, VPC Private Services Access & user IAM
./infra/01_enable_apis_and_psa.sh

# 2. Provision AlloyDB PostgreSQL 18 cluster & instance (~10–15 min) + bind per-cluster SA IAM
./infra/02_create_alloydb_cluster.sh

# 3. Create companion `end-user` BigLake catalog, seed Iceberg tables & BQ sync serving tables (~10s)
pip install -r requirements.txt
./infra/03_prepare_euc_iceberg_catalog.sh

# 4. Render SQL 01–06 for AlloyDB Studio UI (zero proxy required!)
python3 scripts/02_run_sql_suite.py --render-only
# Run sql/rendered/01..06.sql in Cloud Console -> AlloyDB Studio
# (06_verify_part4_end_to_end.sql prints the side-by-side latency & ColumnarScan benchmark table!)
```

Follow **[`docs/IMPLEMENTATION_GUIDE.md`](docs/IMPLEMENTATION_GUIDE.md)** for **AlloyDB Studio UI** clicks, optional **AlloyDB Auth Proxy** automation, and the complete screenshot capture checklist.

---

## Interactive Guided Lab (Antigravity / Agent Skill)

This repository ships with an **interactive Agent Skill** at [`.agents/skills/auraretail-alloydb-lab/SKILL.md`](.agents/skills/auraretail-alloydb-lab/SKILL.md).

1. Clone this repository and open it in **Antigravity** (or Claude Code / Cursor / Codex).
2. Type:
   > **`Start the lab`** *(or: "Walk me through Project 4 interactively")*
3. The agent guides you stage-by-stage (Stages 0–7) across cluster provisioning, all three integration patterns, ColumnarScan verification, and Part 5 readiness with Yes/No gates and troubleshooting.

> **Ready to use this on your own GCP project?** Install the standalone open-source skill [`gcp-alloydb-iceberg-sync`](https://github.com/AbiramiSukumaran/gcp-agentic-data-skills/tree/main/skills/gcp-alloydb-iceberg-sync) in any repository (`npx skills add AbiramiSukumaran/gcp-agentic-data-skills --skill gcp-alloydb-iceberg-sync`).

## Read the Full Technical Blog
See **[`docs/BLOG_POST.md`](docs/BLOG_POST.md)** for the complete business-first technical deep dive grounded in official Google Cloud AlloyDB documentation.

## Local Validation (No Cloud Spend)
```bash
python3 tests/validate_project.py
```

## Security Note
This repository intentionally contains **zero credentials, project IDs, database passwords, or PII**. All cloud identifiers and credentials are parameterized via `.env` (gitignored).
