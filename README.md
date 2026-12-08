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
| **2** | **Managed Table Sync** | `alloydb_sync` *(PG 18 only)* | `v_vip_fulfillment_risk` (one-time) & 4-part `warehouse_inventory` (periodic) | **One-time writable copy** (`import_bq_table`) + **1-hour periodic mirror** (`create_bq_sync_table`) | Gives checkout sub-millisecond local reads on `warehouse_inventory_mirror` and lets support agents **update** live statuses in writable `vip_reroute_queue`. |
| **3** | **Direct Apache Iceberg TAM** | `USING iceberg` + Columnar Engine *(Preview, PG 18+)* | Companion `end-user` BigLake catalog `auraretail_lakehouse_euc` (`bl://.../databases/fulfillment/tables/...`) | **Direct scan** (latest snapshot) + **in-memory `ColumnarScan`** (`google_columnar_engine_add`) | Direct Parquet reads from GCS without routing through BigQuery; sub-second in-memory analytical scans over append-only historical Iceberg data. |

> **Why a companion `end-user` BigLake catalog for Pattern 3?** As documented in Google Cloud's official AlloyDB direct Iceberg Preview docs, `USING iceberg` currently supports **`end-user` credential mode** (not `vended-credentials`) and un-migrated Iceberg schemas with no v2 delete files. Running all three patterns together shows the exact real-world architecture decision matrix instead of hiding Preview constraints!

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
│   ├── 03_prepare_euc_iceberg_catalog.sh      # Creates `end-user` BigLake catalog + seeds append-only Iceberg tables (~5s)
│   └── 99_cleanup.sh                          # Safe teardown of Part 4 resources (preserves Parts 1–3!)
├── sql/
│   ├── 01_setup_operational_storefront.sql    # Live OLTP tables: storefront_customers, live_checkout_carts, interventions
│   ├── 02_pattern1_bigquery_fdw.sql           # Pattern 1: bigquery_server, least-privilege FDW & live checkout join
│   ├── 03_pattern2_alloydb_sync.sql           # Pattern 2: import_bq_table (writable) + create_bq_sync_table (1h mirror)
│   ├── 04_pattern3_direct_iceberg_tam.sql     # Pattern 3: USING iceberg + Columnar Engine (Custom Scan / ColumnarScan)
│   └── 05_part5_agent_ready_views.sql         # Unified views + transactional `trigger_vip_priority_reroute()` for Part 5
├── scripts/
│   ├── 01_seed_euc_iceberg_table.py           # PyIceberg client (`end-user` mode) seeding append-only Parquet Iceberg tables
│   ├── 02_run_sql_suite.py                    # Parameterized runner via psycopg: applies SQL 01–05 & polls sync job status
│   └── 03_verify_part4_end_to_end.py          # Benchmarks FDW vs Sync Mirror vs Direct Iceberg vs ColumnarScan latency
├── okf_extension/
│   └── alloydb_operational_context.md         # OKF v0.2 context extension documenting live AlloyDB operational tables/views
├── docs/
│   ├── IMPLEMENTATION_GUIDE.md                # Step-by-step runbook (AlloyDB Studio UI + Auth Proxy CLI + screenshots)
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

# 3. Create companion `end-user` BigLake catalog & seed append-only Iceberg tables (~10s)
pip install -r requirements.txt
./infra/03_prepare_euc_iceberg_catalog.sh

# 4. Run all 3 SQL patterns (either in AlloyDB Studio UI, or via AlloyDB Auth Proxy + runner script)
source .env && python3 scripts/02_run_sql_suite.py

# 5. Benchmark FDW vs Local Sync Mirror vs Direct Iceberg vs ColumnarScan
source .env && python3 scripts/03_verify_part4_end_to_end.py
```

Follow **[`docs/IMPLEMENTATION_GUIDE.md`](docs/IMPLEMENTATION_GUIDE.md)** for **AlloyDB Studio UI** clicks, **AlloyDB Auth Proxy** setup in Cloud Shell, and the complete screenshot capture checklist.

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
