# Project 4 — Interactive Lab Troubleshooting Reference

Read this reference only when encountering an error during the lab.

1. **`bigquery_fdw` returns 0 rows with NO error message (silent empty result!):**
   - **Cause:** The per-cluster AlloyDB service account (`serviceAccountEmail`) is missing `bigquery.readsessions.getData` (`roles/bigquery.readSessionUser`).
   - **Fix:** Re-run `./infra/02_create_alloydb_cluster.sh` (or bind `roles/bigquery.readSessionUser`, `roles/bigquery.dataViewer`, `roles/bigquery.jobUser`, `roles/biglake.viewer` with `--condition=None`) and wait ~60s for IAM propagation.
2. **`alloydb_sync` fails saying foreign server `bigquery_server` does not exist:**
   - **Cause:** `alloydb_sync` **requires** the `bigquery_fdw` foreign server to be named literally `bigquery_server` (not a custom name).
   - **Fix:** Run `sql/02_pattern1_bigquery_fdw.sql` which creates `SERVER bigquery_server`, plus `CREATE USER MAPPING FOR <user> SERVER bigquery_server;`.
3. **`alloydb_sync` fails with unsupported PostgreSQL version or missing flag:**
   - **Cause:** `alloydb_sync` is supported on **PostgreSQL 18 only** (`--database-version=POSTGRES_18`) and requires `alloydb_sync.enabled=on`.
   - **Fix:** Verify `SELECT version();` shows PostgreSQL 18 and confirm database flags with `gcloud alloydb instances describe "${ALLOYDB_INSTANCE_ID}" --cluster="${ALLOYDB_CLUSTER_ID}" --region="${REGION}"`.
4. **`CREATE EXTENSION alloydb_sync` fails inside a multi-statement transaction:**
   - **Cause:** Official requirement: `CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;` must execute in its **own committed transaction** before calling `import_bq_table` or `create_bq_sync_table`.
   - **Fix:** Execute `CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;` alone first (or use `scripts/02_run_sql_suite.py` which enables `autocommit=True`).
5. **`alloydb_sync.job_status` shows nothing even after calling `import_bq_table`:**
   - **Cause:** Only the exact PostgreSQL user who initiated a sync job can view it in `alloydb_sync.job_status`, cancel it (`cancel_import_job`), or delete it (`delete_bq_sync_table`).
   - **Fix:** Reconnect as the same database user (e.g., `postgres`).
6. **`alloydb_sync` periodic refresh interval truncated or rejected:**
   - **Cause:** `refresh_interval` does not support months/years and truncates mixed units (e.g., `'90 minutes'` → `'1 hour'`).
   - **Fix:** Pass a single whole unit of days, hours `< 24`, minutes `< 60`, or seconds `< 60` (e.g., `'1 hour'::interval`).
7. **Sync job stuck in `QUEUED` or `RUNNING` after worker exhaustion/crash:**
   - **Fix:** As the user who started the job, run:
     ```sql
     UPDATE alloydb_sync.import_job_status
     SET status = 'FAILED'
     WHERE status IN ('QUEUED', 'RUNNING');
     ```
     Then re-run `import_bq_table` with `on_exists = 'replace'`.
8. **Accidentally dropped a periodic sync table with raw `DROP TABLE`:**
   - **Cause:** Raw `DROP TABLE` leaves orphaned background scheduler hooks that keep logging errors and consuming worker slots.
   - **Fix:** Always remove periodic sync tables using `SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');`.
9. **`USING iceberg` fails against Part 3's `auraretail_lakehouse` catalog or throws permission/delete-file error:**
   - **Cause:** AlloyDB direct Apache Iceberg access (Preview, PG 18+) supports **only `end-user` credential mode** (NOT `vended-credentials`), requires NO Iceberg v2 delete files / v3 deletion vectors, and requires NO schema evolution on the underlying table. Also note the URI must use **`databases/`** (NOT `namespaces/`).
   - **Fix:** Use the companion `auraretail_lakehouse_euc` catalog created by `./infra/03_prepare_euc_iceberg_catalog.sh` for `USING iceberg`, and use `bigquery_fdw` / `alloydb_sync` for `auraretail_lakehouse` (`vended-credentials`).
10. **`ERROR: Columnar engine population heap is full during population`:**
    - **Cause:** Large Parquet row groups exceed the per-worker population heap on instances with fewer vCPUs (e.g., 2 vCPU).
    - **Fix:** In the SQL session, run:
      ```sql
      SET google_job_scheduler.max_parallel_workers_per_job = 0;
      SELECT google_columnar_engine_add('historical_vip_fulfillment_log_iceberg');
      ```
11. **`gcloud alloydb instances create` rejects `--assign-inbound-public-ip`:**
    - **Cause:** The flag takes `ASSIGN_IPV4` (or `NO_PUBLIC_IP`), NOT `true`, and requires `password.enforce_complexity=on` + a strong `ALLOYDB_PASSWORD`.
12. **Need to drop a database with recent `alloydb_sync` activity:**
    - **Cause:** The `job_tracker` background worker stays connected for 10 seconds after activity (or continuously while periodic sync tables exist).
    - **Fix:** Delete all sync tables via `alloydb_sync.delete_bq_sync_table(...)` and wait 10s, or run `DROP DATABASE <name> WITH (FORCE);`.
13. **`alloydb_sync.job_status` shows `FAILED` with `non-table entities cannot be read with the storage API`:**
    - **Cause:** `alloydb_sync` streams data through the BigQuery Storage Read API, which cannot directly read a logical BigQuery `VIEW` (such as `auraretail_ds.v_vip_fulfillment_risk`).
    - **Fix:** Materialize the view into a native BigQuery table first (`CREATE OR REPLACE TABLE \`<PROJECT>.auraretail_ds.vip_fulfillment_risk_snapshot\` AS SELECT * FROM \`<PROJECT>.auraretail_ds.v_vip_fulfillment_risk\`;` — included in `sql/00_bq_materialize_sync_sources.sql`), then re-run `alloydb_sync.import_bq_table(...)` with `on_exists = 'replace'`.
14. **`alloydb_sync.job_status` shows `FAILED` with `Invalid project ID '<project>.<catalog>'`:**
    - **Cause:** `alloydb_sync` parses the source identifier strictly as a 3-part `project.dataset.table` string; passing a 4-part BigLake Iceberg identifier (`project.catalog.namespace.table`) causes the parser to treat `<project>.<catalog>` as the project ID.
    - **Fix:** Materialize the 4-part Iceberg table into a 3-part native BigQuery serving table first (`sql/00_bq_materialize_sync_sources.sql` → `auraretail_ds.warehouse_inventory_snapshot`), remove any failed sync registration via `SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');`, and re-run `alloydb_sync.create_bq_sync_table(...)` against the 3-part table.
15. **`gcloud` or `bq` command not found (running locally without Google Cloud SDK):**
    - **Cause:** The `infra/*.sh` setup scripts require `gcloud` and `bq` CLIs, which are not installed by default on local machines (especially Windows).
    - **Fix:** Run the lab in **Google Cloud Shell** (`https://console.cloud.google.com`), where `gcloud`, `bq`, and `python3` are pre-installed, or install the Google Cloud CLI locally and run `gcloud auth login`.
