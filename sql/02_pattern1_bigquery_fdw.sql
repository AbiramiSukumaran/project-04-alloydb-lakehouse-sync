-- =============================================================================
-- Project 4 — SQL 02: Pattern 1 — Live Lakehouse Federation (`bigquery_fdw`)
-- =============================================================================
-- Verified against:
--   https://docs.cloud.google.com/alloydb/docs/configure-access-real-time-data
--
-- Prerequisites:
--   * Database flag `bigquery_fdw.enabled = on` on the AlloyDB primary instance.
--   * Per-cluster `serviceAccountEmail` has:
--       - roles/bigquery.dataViewer
--       - roles/bigquery.readSessionUser   (CRITICAL: missing causes silent empty rows!)
--       - roles/bigquery.jobUser
--       - roles/biglake.viewer
--       - roles/storage.objectViewer (on lakehouse GCS bucket)
--
-- IMPORTANT: The foreign server MUST be named `bigquery_server` so Pattern 2
-- (`alloydb_sync`) can reuse this exact connection without creating a duplicate.
--
-- Replace `{{PROJECT_ID}}`, `{{BQ_DATASET}}`, `{{LAKEHOUSE_CATALOG_ID}}`,
-- `{{ICEBERG_NAMESPACE}}`, and `{{ALLOYDB_USER}}` (done automatically by
-- `scripts/02_run_sql_suite.py`).
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS bigquery_fdw;

-- Mandatory name `bigquery_server` for alloydb_sync compatibility!
CREATE SERVER IF NOT EXISTS bigquery_server
  FOREIGN DATA WRAPPER bigquery_fdw
  OPTIONS (runtime_project '{{PROJECT_ID}}');

-- Least-privilege best practice: restrict foreign server usage from PUBLIC
REVOKE USAGE ON FOREIGN SERVER bigquery_server FROM PUBLIC;
GRANT USAGE ON FOREIGN SERVER bigquery_server TO "{{ALLOYDB_USER}}";

CREATE USER MAPPING IF NOT EXISTS FOR "{{ALLOYDB_USER}}"
  SERVER bigquery_server;

-- 1. Foreign table over Part 3's governed BigQuery view (`v_vip_fulfillment_risk`)
--    NOTE: Column types follow the verified bigquery_fdw mapping (STRING->VARCHAR, INT64->BIGINT, FLOAT64->DOUBLE PRECISION).
DROP FOREIGN TABLE IF EXISTS public.ft_vip_fulfillment_risk;
CREATE FOREIGN TABLE public.ft_vip_fulfillment_risk (
  order_id                   VARCHAR,
  customer_id                VARCHAR,
  order_date                 DATE,
  region                     VARCHAR,
  product_category           VARCHAR,
  net_amount_usd             DOUBLE PRECISION,
  tenure_days                BIGINT,
  churned                    BIGINT,
  shipment_id                VARCHAR,
  warehouse_id               VARCHAR,
  warehouse_name             VARCHAR,
  carrier_id                 VARCHAR,
  carrier_name               VARCHAR,
  penalty_tier               VARCHAR,
  delivery_status            VARCHAR,
  sla_breached               BOOLEAN,
  delay_hours                DOUBLE PRECISION,
  priority_reroute_eligible  BOOLEAN,
  restock_eta_days           BIGINT,
  available_units            BIGINT,
  reorder_threshold          BIGINT,
  stockout_risk_flag         BOOLEAN,
  fulfillment_action_tier    VARCHAR
)
SERVER bigquery_server
OPTIONS (
  project '{{PROJECT_ID}}',
  dataset '{{BQ_DATASET}}',
  table 'v_vip_fulfillment_risk',
  runtime_project '{{PROJECT_ID}}'
);

-- 2. Foreign table over Part 3's 4-part BigLake Apache Iceberg table (`vended-credentials` + schema-evolved!)
--    NOTE: For 4-part BigLake Iceberg tables, `dataset` uses `Catalog.Namespace` format!
DROP FOREIGN TABLE IF EXISTS public.ft_partner_shipments_iceberg;
CREATE FOREIGN TABLE public.ft_partner_shipments_iceberg (
  shipment_id                VARCHAR,
  order_id                   VARCHAR,
  warehouse_id               VARCHAR,
  carrier_id                 VARCHAR,
  delivery_status            VARCHAR,
  sla_breached               BOOLEAN,
  delay_hours                DOUBLE PRECISION,
  priority_reroute_eligible  BOOLEAN,
  restock_eta_days           BIGINT,
  updated_at                 TIMESTAMPTZ
)
SERVER bigquery_server
OPTIONS (
  project '{{PROJECT_ID}}',
  dataset '{{LAKEHOUSE_CATALOG_ID}}.{{ICEBERG_NAMESPACE}}',
  table 'partner_shipments',
  runtime_project '{{PROJECT_ID}}'
);

-- Live zero-copy HTAP query: join AlloyDB operational VIP carts against live BigQuery governed view
SELECT
  c.cart_id,
  sc.full_name,
  c.region,
  c.assigned_warehouse_id,
  c.product_category,
  c.cart_total_usd,
  COUNT(DISTINCT r.order_id) AS recent_vip_breach_orders_on_lane,
  ROUND(COALESCE(SUM(r.net_amount_usd), 0)::NUMERIC, 2) AS lane_vip_revenue_exposed_usd
FROM public.live_checkout_carts AS c
INNER JOIN public.storefront_customers AS sc
  ON c.customer_id = sc.customer_id
LEFT JOIN public.ft_vip_fulfillment_risk AS r
  ON c.assigned_warehouse_id = r.warehouse_id
 AND c.product_category = r.product_category
 AND r.fulfillment_action_tier = 'CRITICAL_REROUTE_AND_RESTOCK'
WHERE sc.cust_tier_cd = 1
  AND c.cart_status = 'CHECKOUT_OPEN'
GROUP BY c.cart_id, sc.full_name, c.region, c.assigned_warehouse_id, c.product_category, c.cart_total_usd
ORDER BY lane_vip_revenue_exposed_usd DESC, c.cart_total_usd DESC
LIMIT 10;

-- Verify live access to Part 3's schema-evolved vended-credentials Iceberg columns via BigQuery pushdown
SELECT
  warehouse_id,
  carrier_id,
  COUNT(*) AS reroute_eligible_shipments,
  ROUND(AVG(restock_eta_days)::NUMERIC, 1) AS avg_restock_eta_days
FROM public.ft_partner_shipments_iceberg
WHERE priority_reroute_eligible = TRUE
GROUP BY warehouse_id, carrier_id
ORDER BY reroute_eligible_shipments DESC;
