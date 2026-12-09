-- =============================================================================
-- Project 4 — BigQuery Pre-Step: Materialize 3-Part Native Sync Source Tables
-- =============================================================================
-- Why this step is REQUIRED for Pattern 2 (`alloydb_sync` on PostgreSQL 18):
--   1. `alloydb_sync` streams data using the BigQuery Storage Read API, which
--      raises `non-table entities cannot be read with the storage API` if
--      pointed directly at a logical BigQuery VIEW (`v_vip_fulfillment_risk`).
--   2. `alloydb_sync.import_bq_table` / `create_bq_sync_table` parse the first
--      argument as 3-part `project.dataset.table` — passing a 4-part Iceberg
--      string (`project.catalog.namespace.table`) fails with
--      `Invalid project ID '<project>.<catalog>'`.
--
-- Solution (standard production pattern — e.g., BigQuery Scheduled Query):
--   Materialize governed views & 4-part Iceberg lakehouse tables into 3-part
--   native BigQuery serving tables inside `{{BQ_DATASET}}`, then sync those
--   tables cleanly into AlloyDB!
--
-- Usage:
--   source .env
--   sed -e "s/{{PROJECT_ID}}/${PROJECT_ID}/g" \
--       -e "s/{{BQ_DATASET}}/${BQ_DATASET}/g" \
--       -e "s/{{LAKEHOUSE_CATALOG_ID}}/${LAKEHOUSE_CATALOG_ID}/g" \
--       -e "s/{{ICEBERG_NAMESPACE}}/${ICEBERG_NAMESPACE}/g" \
--     sql/00_bq_materialize_sync_sources.sql | bq query --use_legacy_sql=false
-- =============================================================================

CREATE OR REPLACE TABLE `{{PROJECT_ID}}.{{BQ_DATASET}}.vip_fulfillment_risk_snapshot`
OPTIONS (
  description = "Materialized 3-part BigQuery serving table from v_vip_fulfillment_risk for AlloyDB alloydb_sync.import_bq_table()."
) AS
SELECT *
FROM `{{PROJECT_ID}}.{{BQ_DATASET}}.v_vip_fulfillment_risk`;

CREATE OR REPLACE TABLE `{{PROJECT_ID}}.{{BQ_DATASET}}.warehouse_inventory_snapshot`
OPTIONS (
  description = "Materialized 3-part BigQuery serving table from 4-part Iceberg warehouse_inventory for AlloyDB alloydb_sync.create_bq_sync_table()."
) AS
SELECT *
FROM `{{PROJECT_ID}}.{{LAKEHOUSE_CATALOG_ID}}.{{ICEBERG_NAMESPACE}}.warehouse_inventory`;

SELECT 'vip_fulfillment_risk_snapshot' AS table_name, COUNT(*) AS row_count
FROM `{{PROJECT_ID}}.{{BQ_DATASET}}.vip_fulfillment_risk_snapshot`
UNION ALL
SELECT 'warehouse_inventory_snapshot', COUNT(*)
FROM `{{PROJECT_ID}}.{{BQ_DATASET}}.warehouse_inventory_snapshot`;
