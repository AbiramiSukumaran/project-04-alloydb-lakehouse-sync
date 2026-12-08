-- =============================================================================
-- Project 4 — SQL 01: Operational Storefront OLTP Schema (AlloyDB PG 18)
-- =============================================================================
-- Creates AuraRetail's live transactional tables inside AlloyDB for PostgreSQL:
--   1. public.storefront_customers        (active customer accounts + VIP flag)
--   2. public.live_checkout_carts         (in-flight carts awaiting order placement)
--   3. public.vip_priority_interventions  (audit ledger of auto-reroutes & upgrades;
--                                          read/written by Part 5 Java ADK agents!)
--
-- Note: `scripts/02_run_sql_suite.py` loads `data/generated/*.csv` via COPY after
-- executing this DDL. If running manually in AlloyDB Studio, this file also seeds
-- 6 representative Enterprise VIP carts idempotently so queries return rows immediately.
-- =============================================================================

CREATE TABLE IF NOT EXISTS public.storefront_customers (
  customer_id            TEXT PRIMARY KEY,
  full_name              TEXT NOT NULL,
  contact_email          TEXT NOT NULL,
  -- Follows Part 2 Knowledge Catalog semantic rule: 1 = Enterprise VIP (highest), 2 = Gold, 3 = Standard
  cust_tier_cd           SMALLINT NOT NULL CHECK (cust_tier_cd IN (1, 2, 3)),
  home_region            TEXT NOT NULL,
  vip_concierge_enabled  BOOLEAN NOT NULL DEFAULT FALSE,
  lifetime_value_usd     NUMERIC(12, 2) NOT NULL DEFAULT 0.00,
  updated_at             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.live_checkout_carts (
  cart_id                TEXT PRIMARY KEY,
  customer_id            TEXT NOT NULL REFERENCES public.storefront_customers(customer_id),
  region                 TEXT NOT NULL,
  assigned_warehouse_id  TEXT NOT NULL,
  fallback_warehouse_id  TEXT NOT NULL,
  assigned_carrier_id    TEXT NOT NULL,
  fallback_carrier_id    TEXT NOT NULL,
  product_category       TEXT NOT NULL,
  item_qty               INTEGER NOT NULL CHECK (item_qty > 0),
  cart_total_usd         NUMERIC(12, 2) NOT NULL CHECK (cart_total_usd > 0),
  shipping_method        TEXT NOT NULL,
  cart_status            TEXT NOT NULL DEFAULT 'CHECKOUT_OPEN',
  created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_live_carts_wh_cat
  ON public.live_checkout_carts (assigned_warehouse_id, product_category);

CREATE INDEX IF NOT EXISTS idx_live_carts_carrier_region
  ON public.live_checkout_carts (assigned_carrier_id, region);

CREATE TABLE IF NOT EXISTS public.vip_priority_interventions (
  intervention_id        BIGSERIAL PRIMARY KEY,
  cart_id                TEXT REFERENCES public.live_checkout_carts(cart_id),
  order_id               TEXT,
  customer_id            TEXT NOT NULL,
  trigger_source         TEXT NOT NULL,  -- e.g., 'CHECKOUT_GUARDRAIL', 'SUPPORT_QUEUE', 'ADK_AGENT_P5'
  original_warehouse_id  TEXT,
  rerouted_warehouse_id  TEXT,
  original_carrier_id    TEXT,
  upgraded_carrier_id    TEXT,
  revenue_protected_usd  NUMERIC(12, 2) NOT NULL DEFAULT 0.00,
  reason_code            TEXT NOT NULL,
  policy_reference       TEXT NOT NULL DEFAULT 'FIN-POL-2026-04',
  action_status          TEXT NOT NULL DEFAULT 'APPLIED',
  actor_id               TEXT NOT NULL DEFAULT 'alloydb-checkout-guard',
  created_at             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS idx_interventions_customer
  ON public.vip_priority_interventions (customer_id, created_at DESC);

-- Minimal idempotent seed (safe when running directly in AlloyDB Studio without CSV COPY)
INSERT INTO public.storefront_customers
  (customer_id, full_name, contact_email, cust_tier_cd, home_region, vip_concierge_enabled, lifetime_value_usd)
VALUES
  ('CUST-000001', 'Elena Vance',      'customer0001@auraretail-demo.example', 1, 'Europe',        TRUE,  22450.00),
  ('CUST-000002', 'Marcus Lindqvist', 'customer0002@auraretail-demo.example', 1, 'Europe',        TRUE,  18900.00),
  ('CUST-000003', 'Priya Nair',       'customer0003@auraretail-demo.example', 1, 'APAC',          TRUE,  24100.00),
  ('CUST-000004', 'Kenji Tanaka',     'customer0004@auraretail-demo.example', 1, 'APAC',          TRUE,  16320.00),
  ('CUST-000005', 'Sofia Rossi',      'customer0005@auraretail-demo.example', 1, 'North America', TRUE,  19780.00),
  ('CUST-000006', 'Liam OConnor',     'customer0006@auraretail-demo.example', 2, 'Europe',        FALSE,  3120.00)
ON CONFLICT (customer_id) DO NOTHING;

INSERT INTO public.live_checkout_carts
  (cart_id, customer_id, region, assigned_warehouse_id, fallback_warehouse_id,
   assigned_carrier_id, fallback_carrier_id, product_category, item_qty,
   cart_total_usd, shipping_method, cart_status)
VALUES
  ('CART-2026-0001', 'CUST-000001', 'Europe',        'WH-EU-FRA',   'WH-EU-AMS',   'CAR-EUROFAST',  'CAR-SKYLINE',   'Electronics', 2, 2499.00, 'STANDARD_EXPRESS', 'CHECKOUT_OPEN'),
  ('CART-2026-0002', 'CUST-000002', 'Europe',        'WH-EU-FRA',   'WH-EU-AMS',   'CAR-EUROFAST',  'CAR-SKYLINE',   'Footwear',    3,  945.00, 'STANDARD_EXPRESS', 'CHECKOUT_OPEN'),
  ('CART-2026-0003', 'CUST-000003', 'APAC',          'WH-APAC-SIN', 'WH-APAC-TYO', 'CAR-APACX',     'CAR-SKYLINE',   'Electronics', 1, 3150.00, 'STANDARD_EXPRESS', 'CHECKOUT_OPEN'),
  ('CART-2026-0004', 'CUST-000004', 'APAC',          'WH-APAC-SIN', 'WH-APAC-TYO', 'CAR-APACX',     'CAR-SKYLINE',   'Apparel',     4, 1280.00, 'STANDARD_EXPRESS', 'CHECKOUT_OPEN'),
  ('CART-2026-0005', 'CUST-000005', 'North America', 'WH-NA-LAX',   'WH-NA-ORD',   'CAR-METROHAUL', 'CAR-METROHAUL', 'Electronics', 2, 1890.00, 'STANDARD_EXPRESS', 'CHECKOUT_OPEN'),
  ('CART-2026-0006', 'CUST-000006', 'Europe',        'WH-EU-AMS',   'WH-EU-FRA',   'CAR-SKYLINE',   'CAR-SKYLINE',   'Home_Living', 1,  420.00, 'STANDARD',         'CHECKOUT_OPEN')
ON CONFLICT (cart_id) DO NOTHING;

SELECT
  (SELECT COUNT(*) FROM public.storefront_customers) AS customers_loaded,
  (SELECT COUNT(*) FROM public.live_checkout_carts)  AS active_carts_loaded;
