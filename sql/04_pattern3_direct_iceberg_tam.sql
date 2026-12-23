-- =============================================================================
-- Project 4 — SQL 04: Pattern 3 — Direct Apache Iceberg Access (`USING iceberg`)
-- & Columnar Engine Acceleration (Preview, AlloyDB PostgreSQL 18+)
-- =============================================================================
-- Verified against:
--   https://docs.cloud.google.com/alloydb/docs/access-iceberg-data-from-alloydb
--
-- Prerequisites:
--   * PostgreSQL 18+ cluster connected as an `alloydbsuperuser` (e.g., `postgres`).
--   * Database flags:
--       - google_columnar_engine.enabled = on
--       - google_columnar_engine.enable_iceberg_reads = on
--       - google_columnar_engine.memory_size_in_mb = 1024 (or higher)
--   * Companion BigLake catalog `{{EUC_LAKEHOUSE_CATALOG_ID}}` created in
--     `end-user` mode (Preview does NOT support `vended-credentials` mode).
--   * Underlying Iceberg tables are append-only Parquet with NO schema migration
--     and NO Iceberg v2 delete files (seeded by `infra/03_prepare_euc_iceberg_catalog.sh`).
--   * NOTE THE URI SEGMENT: uses `databases/` (NOT `namespaces/`):
--       bl://projects/<PROJECT>/catalogs/<CATALOG>/databases/<NAMESPACE>/tables/<TABLE>
-- =============================================================================

-- 1. Mount `carrier_sla_metrics` directly via `USING iceberg` (read-only)
DROP TABLE IF EXISTS public.carrier_sla_metrics_iceberg CASCADE;
CREATE TABLE public.carrier_sla_metrics_iceberg (
  carrier_id             TEXT,
  carrier_name           TEXT,
  region                 TEXT,
  contract_sla_days      INT,
  on_time_rate_pct       DOUBLE PRECISION,
  damage_claim_rate_pct  DOUBLE PRECISION,
  avg_delay_hours        DOUBLE PRECISION,
  penalty_tier           TEXT,
  effective_quarter      TEXT,
  last_audited_at        TIMESTAMP
)
USING iceberg
WITH (
  uri = 'bl://projects/{{PROJECT_ID}}/catalogs/{{EUC_LAKEHOUSE_CATALOG_ID}}/databases/{{ICEBERG_NAMESPACE}}/tables/carrier_sla_metrics'
);

-- 2. Mount append-only `historical_vip_fulfillment_log` (5,000+ rows) for ColumnarScan demo
DROP TABLE IF EXISTS public.historical_vip_fulfillment_log_iceberg;
CREATE TABLE public.historical_vip_fulfillment_log_iceberg (
  event_id               TEXT,
  customer_id            TEXT,
  region                 TEXT,
  warehouse_id           TEXT,
  carrier_id             TEXT,
  product_category       TEXT,
  order_value_usd        DOUBLE PRECISION,
  sla_breached           BOOLEAN,
  delay_hours            DOUBLE PRECISION,
  refund_issued          BOOLEAN,
  refund_amount_usd      DOUBLE PRECISION,
  event_date             DATE,
  event_ts               TIMESTAMP
)
USING iceberg
WITH (
  uri = 'bl://projects/{{PROJECT_ID}}/catalogs/{{EUC_LAKEHOUSE_CATALOG_ID}}/databases/{{ICEBERG_NAMESPACE}}/tables/historical_vip_fulfillment_log'
);

-- Mode A: Direct streaming scan directly against GCS Parquet (latest snapshot)
SELECT
  c.cart_id,
  sc.full_name,
  c.region,
  c.assigned_carrier_id,
  m.carrier_name,
  m.on_time_rate_pct,
  m.avg_delay_hours,
  m.penalty_tier,
  c.fallback_carrier_id AS recommended_carrier
FROM public.live_checkout_carts AS c
INNER JOIN public.storefront_customers AS sc
  ON c.customer_id = sc.customer_id
INNER JOIN public.carrier_sla_metrics_iceberg AS m
  ON c.assigned_carrier_id = m.carrier_id
 AND c.region = m.region
WHERE sc.cust_tier_cd = 1
  AND m.penalty_tier = 'TIER_1_BREACH_WATCH'
ORDER BY c.cart_total_usd DESC
LIMIT 10;

-- Mode B: Populate both Iceberg tables into AlloyDB's in-memory Columnar Engine
-- (Tip: on small instances with large Parquet row groups, run
--  `SET google_job_scheduler.max_parallel_workers_per_job = 0;` first if heap fills.)
SELECT google_columnar_engine_add('carrier_sla_metrics_iceberg');
SELECT google_columnar_engine_add('historical_vip_fulfillment_log_iceberg');

-- Verify columnar cache status (`USABLE` confirms in-memory columnar caching!)
SELECT relation_name, status
FROM g_columnar_relations
WHERE relation_name IN (
  'carrier_sla_metrics_iceberg',
  'historical_vip_fulfillment_log_iceberg'
)
ORDER BY relation_name;

-- Inspect execution plan — expect `Custom Scan (ColumnarScan)`!
EXPLAIN (ANALYZE, COSTS OFF)
SELECT
  region,
  carrier_id,
  COUNT(*) AS total_shipments,
  SUM(CASE WHEN sla_breached THEN 1 ELSE 0 END) AS breached_shipments,
  ROUND(SUM(refund_amount_usd)::NUMERIC, 2) AS total_refunds_usd
FROM public.historical_vip_fulfillment_log_iceberg
WHERE event_date >= DATE '2025-06-01'
GROUP BY region, carrier_id
ORDER BY total_refunds_usd DESC;

-- Snapshot cache refresh (run after external writers append new Iceberg snapshots):
-- SELECT google_columnar_engine_refresh('historical_vip_fulfillment_log_iceberg');
-- Revert back to direct streaming scan:
-- SELECT google_columnar_engine_drop('historical_vip_fulfillment_log_iceberg');
