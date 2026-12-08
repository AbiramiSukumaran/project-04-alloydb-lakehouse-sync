# Turning Lakehouse Insights into Millisecond Storefront Actions with AlloyDB PostgreSQL 18

> **Part 4 of the 5-Part Enterprise Agentic Data Science Series on Google Cloud**
>
> **Stack:** AlloyDB for PostgreSQL 18 (`POSTGRES_18`), Lakehouse Federation (`bigquery_fdw`), Managed Table Sync (`alloydb_sync`), Direct Apache Iceberg Table Access Method (`USING iceberg`, Preview), AlloyDB Columnar Engine (`Custom Scan (ColumnarScan)`), BigLake Iceberg REST Catalog, PyIceberg
>
> **Companion Repository:** [`AbiramiSukumaran/project-04-alloydb-lakehouse-sync`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync)

![AuraRetail Part 4 Architecture](images/alloydb_lakehouse_arch.jpg)

> **Prefer an interactive guided walkthrough?** This repo includes an Agent Skill ([`.agents/skills/auraretail-alloydb-lab/SKILL.md`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/.agents/skills/auraretail-alloydb-lab/SKILL.md)). Clone the repo in **Antigravity**, **Claude Code**, or **Cursor** and type **`Start the lab`** to walk through every step interactively with verification checks and built-in troubleshooting.
>
> Want to run this on your **own** Google Cloud project instead of the AuraRetail dataset? Install the standalone open-source **`gcp-alloydb-iceberg-sync`** skill from [`AbiramiSukumaran/gcp-agentic-data-skills`](https://github.com/AbiramiSukumaran/gcp-agentic-data-skills) (`npx skills add AbiramiSukumaran/gcp-agentic-data-skills --skill gcp-alloydb-iceberg-sync`).

---

## The Business Problem: A Dashboard Doesn't Stop a Bad Checkout

Look at how far **AuraRetail** has come in this series:
- **Part 1 (Gemini Data Science Agent):** Predicted Enterprise VIP churn and revenue risk across four execution engines.
- **Part 2 (Knowledge Catalog & Context Sets):** Closed the semantic gap so every agent agrees `cust_tier_cd = 1` is Enterprise VIP, `rev_adj_flg = 'N'` defines clean Net Revenue, and `FIN-POL-2026-04` governs 30-day VIP refund exceptions.
- **Part 3 (Borderless Lakehouse):** Unified Supply Chain (Managed Spark), Finance (BigQuery Time Travel), and ML (PyIceberg) on **one live Apache Iceberg copy** managed by BigLake Metastore (`vended-credentials`) — pinpointing stockouts at **`WH-EU-FRA`** and **`WH-APAC-SIN`** and chronic SLA breaches on **`CAR-EUROFAST`** and **`CAR-APACX`**.

Now imagine it's Monday morning. An Enterprise VIP in Frankfurt opens checkout with a **$2,499 Electronics cart** (`CART-2026-0001`).

If AuraRetail's live storefront database only refreshes via a brittle nightly reverse-ETL script, it ships that VIP order out of stocked-out `WH-EU-FRA` on delayed `CAR-EUROFAST` — triggering *another* SLA breach, refund exception, and churned high-LTV customer.

**In one sentence, Part 4 brings live BigQuery and Apache Iceberg intelligence straight into AlloyDB for PostgreSQL 18 so checkout and customer-support apps reroute at-risk VIP orders in milliseconds—with zero custom ETL pipelines.**

![Live VIP Checkout Rescue: Before vs After](images/vip_checkout_rescue_flow.jpg)

---

## The Real Architecture Decision: Why *Three* Patterns Exist on AlloyDB PostgreSQL 18

Teams often ask: *"Should we use `bigquery_fdw`, `alloydb_sync`, or `USING iceberg`?"*

The honest Staff/Principal answer: **they solve three distinct operational problems—and they run side by side on the exact same AlloyDB PostgreSQL 18 instance.**

![Choosing Your AlloyDB PostgreSQL 18 Lakehouse Integration Pattern](images/three_patterns_matrix.jpg)

| Dimension | 1. Live Federation (`bigquery_fdw`) | 2. Managed Sync (`alloydb_sync`, PG 18) | 3. Direct Iceberg (`USING iceberg`, Preview) |
|---|---|---|---|
| **Data path** | AlloyDB → BigQuery Storage Read API (in place) | AlloyDB background worker copies from BigQuery into local heap | AlloyDB Columnar Engine reads Parquet directly from GCS / `bl://` |
| **Freshness** | **Real-time** | Static snapshot (`import_bq_table`) or **scheduled mirror** (`create_bq_sync_table`) | **Latest snapshot** (direct scan) or cached snapshot (`refresh()`) |
| **Writable in AlloyDB?** | Read-only | **Yes** (`import_bq_table`) / Read-only (`create_bq_sync_table`) | Read-only (`SELECT` only) |
| **BigLake `vended-credentials`?** | ✅ Yes (via BigQuery) | ✅ Yes (via BigQuery) | ❌ Preview supports `end-user` mode only |
| **Schema-evolved Iceberg / v2 deletes?** | ✅ Yes (via BigQuery) | ✅ Yes (via BigQuery) | ❌ Preview requires un-migrated schema & no v2 delete files |
| **Typical latency & concurrency** | Analytical pushdown (hundreds of ms to seconds) | **Sub-ms to low-ms OLTP**, scales across AlloyDB read pools | Fast streaming scan or **sub-second in-memory `ColumnarScan`** |
| **Best for in AuraRetail** | Governed view `v_vip_fulfillment_risk` & evolved `partner_shipments` | Writable `vip_reroute_queue` + 1-hour `warehouse_inventory_mirror` | `carrier_sla_metrics` & append-only historical fulfillment logs |

---

## Step 1: One Clean AlloyDB PostgreSQL 18 Cluster (Zero Post-Create Restarts)

Both `alloydb_sync` and direct `USING iceberg` require **PostgreSQL 18 (`--database-version=POSTGRES_18`)**. Setting all database flags *during* primary instance creation avoids a slow post-create restart ([`infra/02_create_alloydb_cluster.sh`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/infra/02_create_alloydb_cluster.sh)):

```bash
gcloud alloydb clusters create "${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" \
  --database-version=POSTGRES_18 \
  --network="${ALLOYDB_NETWORK}" \
  --password="${ALLOYDB_PASSWORD}" \
  --subscription-type="${ALLOYDB_SUBSCRIPTION_TYPE}"  # STANDARD or TRIAL (30-day free!)

gcloud alloydb instances create "${ALLOYDB_INSTANCE_ID}" \
  --cluster="${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" \
  --instance-type=PRIMARY \
  --cpu-count="${ALLOYDB_CPU_COUNT}" \
  --assign-inbound-public-ip=ASSIGN_IPV4 \
  --database-flags="password.enforce_complexity=on,bigquery_fdw.enabled=on,alloydb_sync.enabled=on,google_columnar_engine.enabled=on,google_columnar_engine.enable_iceberg_reads=on,google_columnar_engine.memory_size_in_mb=1024"
```

> **Two CLI gotchas worth remembering:**
> 1. `--assign-inbound-public-ip` requires **`ASSIGN_IPV4`** (not `true`) and mandates `password.enforce_complexity=on`.
> 2. Fetch the **per-cluster** service account via `gcloud beta alloydb clusters describe ... --format="value(serviceAccountEmail)"` and grant **five** roles: `roles/bigquery.dataViewer`, **`roles/bigquery.readSessionUser`**, `roles/bigquery.jobUser`, `roles/biglake.viewer`, and `roles/storage.objectViewer` on the warehouse bucket. **If `bigquery.readsessions.getData` is omitted, `bigquery_fdw` returns 0 rows silently with no error!**

> 📸 **[Capture Screenshot 1 — `docs/images/ss_01_alloydb_pg18_cluster_flags.png`]:** *AlloyDB Console showing `POSTGRES_18`, `Ready`, `serviceAccountEmail`, and database flags.*

---

## Step 2: Pattern 1 — Live Lakehouse Federation (`bigquery_fdw`)

In [`sql/02_pattern1_bigquery_fdw.sql`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/sql/02_pattern1_bigquery_fdw.sql), we create the foreign server and restrict `USAGE` away from `PUBLIC`:

```sql
CREATE EXTENSION IF NOT EXISTS bigquery_fdw;

-- Mandatory name `bigquery_server` so Pattern 2 (`alloydb_sync`) reuses it!
CREATE SERVER IF NOT EXISTS bigquery_server
  FOREIGN DATA WRAPPER bigquery_fdw
  OPTIONS (runtime_project 'YOUR_PROJECT_ID');

REVOKE USAGE ON FOREIGN SERVER bigquery_server FROM PUBLIC;
GRANT USAGE ON FOREIGN SERVER bigquery_server TO postgres;

CREATE USER MAPPING IF NOT EXISTS FOR postgres SERVER bigquery_server;
```

Notice the **4-part BigLake Iceberg trick** when mapping Part 3's schema-evolved, `vended-credentials` `partner_shipments` table directly: pass `Catalog.Namespace` inside the `dataset` option!

```sql
CREATE FOREIGN TABLE public.ft_partner_shipments_iceberg (
  shipment_id VARCHAR,
  order_id VARCHAR,
  warehouse_id VARCHAR,
  carrier_id VARCHAR,
  sla_breached BOOLEAN,
  priority_reroute_eligible BOOLEAN,
  restock_eta_days BIGINT
)
SERVER bigquery_server
OPTIONS (
  project 'YOUR_PROJECT_ID',
  dataset 'auraretail_lakehouse.fulfillment',
  table 'partner_shipments',
  runtime_project 'YOUR_PROJECT_ID'
);
```

Now AlloyDB joins live `public.live_checkout_carts` against Part 3's governed `v_vip_fulfillment_risk` view and schema-evolved Iceberg columns **with zero copies**.

> 📸 **[Capture Screenshot 2 — `docs/images/ss_02_pattern1_bigquery_fdw_join.png`]:** *AlloyDB Studio live join across operational carts and BigQuery/Iceberg foreign tables.*

---

## Step 3: Pattern 2 — Managed Table Sync (`alloydb_sync`, PostgreSQL 18)

A high-concurrency checkout microservice shouldn't fire a BigQuery query on every cart refresh—and customer-support agents need a **writable** queue to record dispatch updates.

Enter PostgreSQL 18's **`alloydb_sync`** extension ([`sql/03_pattern2_alloydb_sync.sql`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/sql/03_pattern2_alloydb_sync.sql)):

```sql
-- Must run in its OWN committed transaction!
CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;

-- A) One-time WRITABLE copy for support agents to update in place
SELECT alloydb_sync.import_bq_table(
  'YOUR_PROJECT_ID.auraretail_ds.v_vip_fulfillment_risk',
  'public.vip_reroute_queue',
  'replace',
  ARRAY['order_id']
);

-- B) Periodic READ-ONLY mirror refreshing every 1 hour from Part 3's 4-part Iceberg table
SELECT alloydb_sync.create_bq_sync_table(
  'YOUR_PROJECT_ID.auraretail_lakehouse.fulfillment.warehouse_inventory',
  'public.warehouse_inventory_mirror',
  '1 hour'::interval,
  'replace',
  ARRAY['warehouse_id', 'product_category']
);
```

Three production rules straight from the official docs:
1. **`refresh_interval` must be a single whole unit** (`'1 hour'`, `'12 hours'`, `'30 minutes'`). Mixed units like `'90 minutes'` silently truncate to `'1 hour'`; months/years aren't supported.
2. **Monitor with `alloydb_sync.job_status`** as the *same* database user who started the job (other users see empty results).
3. **Never run raw `DROP TABLE` on a periodic mirror** — always call `SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');` so background scheduler hooks are cleaned up.

Once complete, we `ALTER TABLE` and `UPDATE` `public.vip_reroute_queue` locally to auto-escalate every `CRITICAL_REROUTE_AND_RESTOCK` order to `CAR-SKYLINE`.

> 📸 **[Capture Screenshot 3 — `docs/images/ss_03_pattern2_alloydb_sync_status.png`]:** *`alloydb_sync.job_status` completed runs and `AUTO_ESCALATED` support queue rows.*

---

## Step 4: Pattern 3 — Direct Apache Iceberg (`USING iceberg`) + Columnar Engine

For append-only Parquet datasets that AlloyDB should read **directly from GCS without BigQuery in the loop**, we use the PostgreSQL Table Access Method **`USING iceberg`** (Preview, PG 18+) backed by a companion **`end-user`** BigLake catalog (`auraretail_lakehouse_euc`, seeded in ~10 seconds via PyIceberg in [`scripts/01_seed_euc_iceberg_table.py`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/scripts/01_seed_euc_iceberg_table.py)).

Notice the exact URI syntax—BigLake's AlloyDB URI uses **`databases/`** (not `namespaces/`):

```sql
CREATE TABLE public.historical_vip_fulfillment_log_iceberg (
  event_id TEXT,
  customer_id TEXT,
  region TEXT,
  warehouse_id TEXT,
  carrier_id TEXT,
  product_category TEXT,
  order_value_usd DOUBLE PRECISION,
  sla_breached BOOLEAN,
  delay_hours DOUBLE PRECISION,
  refund_issued BOOLEAN,
  refund_amount_usd DOUBLE PRECISION,
  event_date DATE,
  event_ts TIMESTAMP
)
USING iceberg
WITH (
  uri = 'bl://projects/YOUR_PROJECT_ID/catalogs/auraretail_lakehouse_euc/databases/fulfillment/tables/historical_vip_fulfillment_log'
);

-- Populate into in-memory Columnar Engine
SELECT google_columnar_engine_add('historical_vip_fulfillment_log_iceberg');

-- Verify status = 'USABLE'
SELECT relation_name, status
FROM g_columnar_relations
WHERE relation_name = 'historical_vip_fulfillment_log_iceberg';
```

Running `EXPLAIN (ANALYZE, COSTS OFF)` confirms **`Custom Scan (ColumnarScan)`** executing vectorized aggregations straight out of AlloyDB's columnar memory store! Whenever external writers append a new Iceberg snapshot (`python3 scripts/01_seed_euc_iceberg_table.py --append-demo-rows 250`), refresh the cache with a single line:

```sql
SELECT google_columnar_engine_refresh('historical_vip_fulfillment_log_iceberg');
```

> 📸 **[Capture Screenshot 4 — `docs/images/ss_04_pattern3_columnar_scan_plan.png`]:** *`g_columnar_relations` (`USABLE`) and `EXPLAIN (ANALYZE, COSTS OFF)` displaying `Custom Scan (ColumnarScan)`.*

---

## Step 5: Live VIP Checkout Rescue (And Handoff to Part 5!)

Finally, [`sql/05_part5_agent_ready_views.sql`](https://github.com/AbiramiSukumaran/project-04-alloydb-lakehouse-sync/blob/main/sql/05_part5_agent_ready_views.sql) unifies **all layers** into `public.v_live_vip_checkout_guard` (live OLTP carts + 1-hour synced `warehouse_inventory_mirror` + columnar-cached `carrier_sla_metrics_iceberg`) and exposes a safe, transactional PostgreSQL function:

```sql
SELECT * FROM public.trigger_vip_priority_reroute('CART-2026-0001', 'part4-demo-runner');
```

In a single ACID transaction, Elena Vance's **$2,499.00** Enterprise VIP cart is:
- Rerouted from stocked-out **`WH-EU-FRA` → `WH-EU-AMS`**
- Upgraded from breach-watch **`CAR-EUROFAST` → `CAR-SKYLINE`** (`VIP_PRIORITY_AIR_UPGRADE`)
- Recorded in immutable audit table `public.vip_priority_interventions` citing **`FIN-POL-2026-04`**

Run `python3 scripts/03_verify_part4_end_to_end.py` to compare live query latencies across `bigquery_fdw`, `alloydb_sync`, `USING iceberg` (`ColumnarScan`), and the unified checkout guard view side by side!

> 📸 **[Capture Screenshot 5 — `docs/images/ss_05_live_vip_rescue_ledger.png`]:** *Live VIP cart rescue output, audit ledger, and side-by-side latency benchmark table.*

---

## What's Next: Part 5 — ADK + MCP Toolbox for Databases (Java)

AuraRetail's data & operational planes are now completely connected:
- **Part 1:** Gemini Data Science Agent analytics & BQML
- **Part 2:** Knowledge Catalog semantic grounding & Remote MCP (`https://dataplex.googleapis.com/mcp`)
- **Part 3:** Zero-copy Apache Iceberg lakehouse across Spark, BigQuery & PyIceberg
- **Part 4 (Done!):** AlloyDB PostgreSQL 18 real-time federation, managed sync & direct Iceberg Columnar Engine

In **Part 5**, we cap the series by building an **enterprise Java multi-agent research & operations graph** using **Agent Development Kit (ADK for Java)** and **MCP Toolbox for Databases** — combining Part 2's Knowledge Catalog Remote MCP, Part 3's BigQuery/Iceberg insights, and Part 4's `v_live_vip_checkout_guard` + `trigger_vip_priority_reroute()` into an auditable autonomous workflow.

*(Tip: Remember to run `./infra/99_cleanup.sh` if you aren't jumping straight into Part 5 so AlloyDB compute stops accruing charges—it preserves Parts 1–3!)*
