-- =============================================================================
-- Project 4 — SQL 03: Pattern 2 — Managed Table Sync (`alloydb_sync`, PG 18)
-- =============================================================================
-- Verified against:
--   https://docs.cloud.google.com/alloydb/docs/sync-bigquery-data-to-alloydb
--
-- Prerequisites:
--   * PostgreSQL 18 (`--database-version=POSTGRES_18`) — required!
--   * Database flags `alloydb_sync.enabled = on` and `bigquery_fdw.enabled = on`.
--   * Foreign server named EXACTLY `bigquery_server` (created in SQL 02).
--   * Run `CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;` in its OWN
--     committed transaction before calling sync functions!
--
-- IMPORTANT (Live-verified Storage Read API & 3-part naming rules):
--   * `alloydb_sync` uses the BigQuery Storage Read API, which rejects logical
--     BigQuery VIEWs (`non-table entities cannot be read with the storage API`).
--   * `alloydb_sync` parses the source string as 3-part `project.dataset.table`
--     and rejects 4-part `project.catalog.namespace.table` names.
--   * Run `sql/00_bq_materialize_sync_sources.sql` in BigQuery first to create
--     the 3-part native serving tables `vip_fulfillment_risk_snapshot` and
--     `warehouse_inventory_snapshot`!
--
-- Demonstrates BOTH sync modes:
--   A. One-time writable import (`import_bq_table`) -> `public.vip_reroute_queue`
--      Editable local table so support/ops agents can update dispatch statuses.
--   B. Periodic read-only mirror (`create_bq_sync_table`) -> `public.warehouse_inventory_mirror`
--      Refreshes automatically every '1 hour' (single whole unit < 24h) from
--      the materialized BigQuery serving table!
-- =============================================================================

-- Step 1: Must execute in its own committed transaction (per official best practice)
CREATE EXTENSION IF NOT EXISTS alloydb_sync CASCADE;

-- Step 2A: One-time writable import of materialized VIP risk table -> public.vip_reroute_queue
-- Returns a job UUID that can be tracked inside `alloydb_sync.job_status`
SELECT alloydb_sync.import_bq_table(
  '{{PROJECT_ID}}.{{BQ_DATASET}}.vip_fulfillment_risk_snapshot',
  'public.vip_reroute_queue',
  'replace',
  ARRAY['order_id']
) AS one_time_import_job_id;

-- Step 2B: Periodic read-only mirror of materialized warehouse_inventory -> public.warehouse_inventory_mirror
-- CRITICAL RULES:
--   * Source MUST be a 3-part native BigQuery table (`project.dataset.table`).
--   * `refresh_interval` MUST be a single whole unit (e.g., '1 hour', NOT '90 minutes').
--   * `on_exists` SHOULD be 'replace' so scheduled refreshes update the table cleanly.
--   * Always delete via `alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror')`
--     — NEVER raw `DROP TABLE` (which leaves orphaned background scheduler hooks!).
SELECT alloydb_sync.create_bq_sync_table(
  '{{PROJECT_ID}}.{{BQ_DATASET}}.warehouse_inventory_snapshot',
  'public.warehouse_inventory_mirror',
  '1 hour'::interval,
  'replace',
  ARRAY['warehouse_id', 'product_category']
) AS periodic_sync_job_id;

-- Step 3: Monitor asynchronous sync jobs (visible to the user who initiated the job)
SELECT
  import_id,
  status,
  records_processed,
  total_records,
  error_message
FROM alloydb_sync.job_status
ORDER BY import_id DESC
LIMIT 10;

-- =============================================================================
-- Step 4 (Run AFTER `job_status` reports both jobs complete):
--   Extend the WRITABLE `public.vip_reroute_queue` with operational agent workflow
--   columns and verify sub-millisecond checkout lookup against the local mirror!
--   (Executed automatically after polling by `scripts/02_run_sql_suite.py`.)
-- =============================================================================
-- ALTER TABLE public.vip_reroute_queue
--   ADD COLUMN IF NOT EXISTS reroute_status TEXT DEFAULT 'PENDING',
--   ADD COLUMN IF NOT EXISTS upgraded_carrier_id TEXT,
--   ADD COLUMN IF NOT EXISTS assigned_agent TEXT,
--   ADD COLUMN IF NOT EXISTS updated_in_alloydb_at TIMESTAMPTZ;
--
-- UPDATE public.vip_reroute_queue
-- SET
--   reroute_status = 'AUTO_ESCALATED',
--   upgraded_carrier_id = 'CAR-SKYLINE',
--   assigned_agent = 'concierge-eu-apac-bot',
--   updated_in_alloydb_at = NOW()
-- WHERE fulfillment_action_tier = 'CRITICAL_REROUTE_AND_RESTOCK'
--   AND reroute_status = 'PENDING';
--
-- -- SAFE TEARDOWN (only run when removing the periodic mirror!):
-- -- SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');
