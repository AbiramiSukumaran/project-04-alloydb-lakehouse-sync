# Project 4 — Step-by-Step Implementation Guide & Screenshot Checklist

> **Estimated Time:** ~35–45 minutes *(includes ~10–15 min one-time AlloyDB PostgreSQL 18 cluster & primary instance creation)*.
>
> **Prerequisites:**
> - **Part 1** BigQuery dataset `auraretail_ds` loaded in multi-region **`US`**.
> - **Part 3** BigLake Iceberg REST Catalog `auraretail_lakehouse` (`fulfillment.partner_shipments`, `warehouse_inventory`, `carrier_sla_metrics`) and governed view `auraretail_ds.v_vip_fulfillment_risk` active in **`US`**.
> - `gcloud` authenticated in **Cloud Shell** (or local terminal with `gcloud auth login` + `gcloud auth application-default login`).

---

## Step 1 — Configure `.env` (Never Commit Secrets)

```bash
cp .env.example .env
```

Edit `.env` and set:
- `PROJECT_ID` — your GCP Project ID
- `REGION` — e.g. `us-central1`
- `GCS_LAKEHOUSE_BUCKET` — same bucket used in Part 3 *(Part 4 writes companion `end-user` tables strictly under `/euc_warehouse/`, leaving Part 3's `/warehouse/` untouched)*
- `ALLOYDB_PASSWORD` — strong password satisfying `password.enforce_complexity=on` (uppercase, lowercase, digit, symbol)
- `PRINCIPAL_EMAIL` — `user:your-email@domain.com`
- **Optional cost saver:** set `ALLOYDB_SUBSCRIPTION_TYPE="TRIAL"` and `ALLOYDB_CPU_COUNT="8"` to use AlloyDB's 30-day free trial cluster (if eligible in your project), otherwise keep `STANDARD` (`2 vCPU`).

Verify locally first (zero cloud spend):
```bash
python3 tests/validate_project.py
```

---

## Step 2 — Enable APIs, Private Services Access & User IAM

```bash
./infra/01_enable_apis_and_psa.sh
```

What this checks/configures idempotently:
- Enables `alloydb`, `compute`, `servicenetworking`, `cloudresourcemanager`, `bigquery`, `bigquerystorage`, `biglake`, `storage`, `dataplex`, and `serviceusage`.
- Checks whether `servicenetworking.googleapis.com` VPC peering already exists on `ALLOYDB_NETWORK` (`default`); only allocates `/16` address range + connects peering if absent.
- Grants least-privilege user IAM roles with `--condition=None`.

---

## Step 3 — Provision AlloyDB PostgreSQL 18 & Cluster SA IAM (~10–15 min)

```bash
./infra/02_create_alloydb_cluster.sh
```

Key verified configuration baked in at creation time (no extra instance restart needed!):
- `--database-version=POSTGRES_18` *(required for `alloydb_sync` and direct `USING iceberg`)*
- `--assign-inbound-public-ip=ASSIGN_IPV4` *(exact enum; requires `password.enforce_complexity=on`)*
- `--database-flags`:
  - `password.enforce_complexity=on`
  - `bigquery_fdw.enabled=on`
  - `alloydb_sync.enabled=on`
  - `google_columnar_engine.enabled=on`
  - `google_columnar_engine.enable_iceberg_reads=on`
  - `google_columnar_engine.memory_size_in_mb=1024`
- Retrieves the per-cluster `serviceAccountEmail` via `gcloud beta alloydb clusters describe` and binds:
  - `roles/bigquery.dataViewer`
  - `roles/bigquery.readSessionUser` *(prevents silent empty `bigquery_fdw` results!)*
  - `roles/bigquery.jobUser`
  - `roles/biglake.viewer`
  - `roles/storage.objectViewer` on `gs://${GCS_LAKEHOUSE_BUCKET}`

Verify cluster status:
```bash
source .env
gcloud alloydb instances describe "${ALLOYDB_INSTANCE_ID}" \
  --cluster="${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" \
  --project="${PROJECT_ID}" \
  --format="table(name,state,machineConfig.cpuCount,databaseFlags)"
```

> 📸 **Screenshot 1 (`ss_01_alloydb_pg18_cluster_flags.png`):** *Cloud Console → AlloyDB → `auraretail-pg18-cluster` Overview showing `PostgreSQL 18`, `Ready` primary instance, `serviceAccountEmail`, and database flags.*

---

## Step 4 — Create Companion `end-user` BigLake Catalog & Seed Iceberg Tables (~10s)

```bash
pip install -r requirements.txt
./infra/03_prepare_euc_iceberg_catalog.sh
```

Why a companion `end-user` catalog (`auraretail_lakehouse_euc`) and BigQuery serving tables?
- AlloyDB's direct **`USING iceberg` (Preview, PG 18+)** supports **only `end-user` credential mode** (not `vended-credentials`) and un-migrated Parquet tables without Iceberg v2 delete files.
- `alloydb_sync` streams via the BigQuery Storage Read API (rejecting logical BigQuery views) and parses strictly 3-part `project.dataset.table` names (rejecting 4-part `project.catalog.namespace.table`), so this script also runs `sql/00_bq_materialize_sync_sources.sql` to create `vip_fulfillment_risk_snapshot` and `warehouse_inventory_snapshot`.
- Meanwhile, Part 3's evolved `auraretail_lakehouse` (`vended-credentials`) stays intact and is queried live via **Pattern 1 (`bigquery_fdw`)**!

---

## Step 5 — Execute All 3 SQL Patterns + Live VIP Rescue

Choose **Option A (AlloyDB Studio UI — zero proxy)** OR **Option B (Cloud Shell + AlloyDB Auth Proxy — fully automated + benchmark table)**:

### Option A — AlloyDB Studio UI (Browser)
1. Render ready-to-paste SQL files (written to gitignored `sql/rendered/`):
   ```bash
   source .env && python3 scripts/02_run_sql_suite.py --render-only
   ```
2. Open **Cloud Console → AlloyDB → `auraretail-pg18-cluster` → AlloyDB Studio** and sign in (`postgres` / `postgres` / your `ALLOYDB_PASSWORD`).
3. Run each rendered file in order:
   - `sql/rendered/01_setup_operational_storefront.sql`
   - `sql/rendered/02_pattern1_bigquery_fdw.sql`
   - `sql/rendered/03_pattern2_alloydb_sync.sql` *(Run `CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;` alone first so it commits in its own transaction! Poll `alloydb_sync.job_status` until finished, then run the uncommented `ALTER`/`UPDATE` block on `vip_reroute_queue`.)*
   - `sql/rendered/04_pattern3_direct_iceberg_tam.sql`
   - `sql/rendered/05_part5_agent_ready_views.sql`
   - `sql/rendered/06_verify_part4_end_to_end.sql` *(Pure-SQL benchmark table + `ColumnarScan` check — zero proxy required!)*

### Option B — CLI via AlloyDB Auth Proxy (Optional Automation)
1. Download AlloyDB Auth Proxy in Cloud Shell (once):
   ```bash
   curl -fsSL -o alloydb-auth-proxy \
     https://storage.googleapis.com/alloydb-auth-proxy/v1.18.0/alloydb-auth-proxy.linux.amd64
   chmod +x alloydb-auth-proxy
   ```
2. Start the proxy in a second terminal tab (or background):
   ```bash
   set -a && source .env && set +a
   ./alloydb-auth-proxy \
     "projects/${PROJECT_ID}/locations/${REGION}/clusters/${ALLOYDB_CLUSTER_ID}/instances/${ALLOYDB_INSTANCE_ID}" \
     --public-ip --port=5432
   ```
3. Run the automated SQL suite (loads all 120 customers + 40 carts, runs SQL 01–06, polls `alloydb_sync.job_status`, updates writable `vip_reroute_queue`):
   ```bash
   python3 scripts/02_run_sql_suite.py
   ```
4. *(Optional)* Test live Columnar Engine cache refresh after appending a new Iceberg snapshot:
   ```bash
   python3 scripts/01_seed_euc_iceberg_table.py --append-demo-rows 250
   ```
   Then run in AlloyDB Studio or `psql`:
   ```sql
   SELECT google_columnar_engine_refresh('historical_vip_fulfillment_log_iceberg');
   SELECT COUNT(*) FROM public.historical_vip_fulfillment_log_iceberg;  -- 5,250 rows!
   ```

---

## Step 6 — Run End-to-End Verification & Latency Benchmark

### Recommended (Zero Proxy — Pure SQL in AlloyDB Studio UI)
Run **`sql/06_verify_part4_end_to_end.sql`** (or `sql/rendered/06_verify_part4_end_to_end.sql`) directly in **AlloyDB Studio UI**:
```sql
SELECT * FROM public.verify_part4_end_to_end();
```

### Optional (Only if already running AlloyDB Auth Proxy from Option B)
```bash
python3 scripts/03_verify_part4_end_to_end.py
```

Confirms:
- `bigquery_fdw` live view read latency
- `alloydb_sync` local 1-hour mirror & writable queue latency (sub-millisecond/low-ms)
- `g_columnar_relations` showing `status = USABLE`
- `EXPLAIN (COSTS OFF)` plan showing **`Custom Scan (ColumnarScan)`** on `historical_vip_fulfillment_log_iceberg`
- Logged VIP priority intervention protecting `CART-2026-0001` (`WH-EU-FRA` → `WH-EU-AMS`, `CAR-EUROFAST` → `CAR-SKYLINE`)

---

## Screenshot Capture Checklist (For Blog / Presentation)

| # | Filename | What to Capture |
|---|---|---|
| 1 | `ss_01_alloydb_pg18_cluster_flags.png` | AlloyDB Console Overview: `POSTGRES_18`, `Ready`, cluster `serviceAccountEmail`, enabled lakehouse flags |
| 2 | `ss_02_pattern1_bigquery_fdw_join.png` | AlloyDB Studio running `02_pattern1_bigquery_fdw.sql`: live join of `live_checkout_carts` with `ft_vip_fulfillment_risk` & evolved `ft_partner_shipments_iceberg` |
| 3 | `ss_03_pattern2_alloydb_sync_status.png` | `alloydb_sync.job_status` showing completed sync jobs + `vip_reroute_queue` `AUTO_ESCALATED` counts |
| 4 | `ss_04_pattern3_columnar_scan_plan.png` | `g_columnar_relations` (`USABLE`) + `EXPLAIN (ANALYZE, COSTS OFF)` showing **`Custom Scan (ColumnarScan)`** |
| 5 | `ss_05_live_vip_rescue_ledger.png` | `trigger_vip_priority_reroute('CART-2026-0001')` output + `vip_priority_interventions` audit table & terminal benchmark summary |

---

## Step 7 — Safe Teardown (Reminder: Keep for Part 5 or Delete to Stop Compute Charges!)

> **Periodic Sync Safety Rule:** If you ever remove *just* the mirror table inside a live database, **always** run:
> ```sql
> SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');
> ```
> Never run raw `DROP TABLE` on a synced mirror table (orphaned background scheduler hooks cause repeated errors).

To remove all Project 4 resources (while preserving Parts 1–3: `auraretail_ds`, Knowledge Catalog, and `auraretail_lakehouse`):
```bash
./infra/99_cleanup.sh
```
