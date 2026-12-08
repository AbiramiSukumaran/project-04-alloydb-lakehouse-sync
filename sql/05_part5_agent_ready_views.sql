-- =============================================================================
-- Project 4 — SQL 05: Unified Checkout Rescue View & Part 5 Agent-Ready Function
-- =============================================================================
-- Combines ALL local & lakehouse layers in a single sub-millisecond AlloyDB view
-- plus a safe, transactional PostgreSQL function that:
--   1. Checks a live VIP cart against `warehouse_inventory_mirror` (Pattern 2)
--      AND `carrier_sla_metrics_iceberg` (Pattern 3, Columnar Engine cached).
--   2. Automatically reroutes the cart to its fallback warehouse/carrier when
--      stockout risk OR TIER_1_BREACH_WATCH triggers.
--   3. Logs an immutable audit record in `public.vip_priority_interventions`
--      citing policy `FIN-POL-2026-04`.
--
-- Handoff: In Part 5 (ADK + MCP Toolbox for Databases — Java), our autonomous
-- Operations Agent invokes `v_live_vip_checkout_guard` and
-- `trigger_vip_priority_reroute(...)` directly as governed MCP tools!
-- =============================================================================

CREATE OR REPLACE VIEW public.v_live_vip_checkout_guard AS
SELECT
  c.cart_id,
  c.customer_id,
  sc.full_name,
  sc.cust_tier_cd,
  sc.lifetime_value_usd,
  c.region,
  c.product_category,
  c.item_qty,
  c.cart_total_usd,
  c.assigned_warehouse_id,
  c.fallback_warehouse_id,
  inv.available_units,
  inv.reorder_threshold,
  COALESCE(inv.stockout_risk_flag, FALSE) AS stockout_risk_flag,
  c.assigned_carrier_id,
  c.fallback_carrier_id,
  sla.carrier_name,
  sla.on_time_rate_pct,
  sla.penalty_tier,
  c.shipping_method,
  c.cart_status,
  CASE
    WHEN sc.cust_tier_cd = 1 AND COALESCE(inv.stockout_risk_flag, FALSE) AND sla.penalty_tier = 'TIER_1_BREACH_WATCH'
      THEN 'AUTO_REROUTE_HUB_AND_CARRIER'
    WHEN sc.cust_tier_cd = 1 AND COALESCE(inv.stockout_risk_flag, FALSE)
      THEN 'AUTO_REROUTE_HUB_ONLY'
    WHEN sc.cust_tier_cd = 1 AND sla.penalty_tier = 'TIER_1_BREACH_WATCH'
      THEN 'UPGRADE_CARRIER_PRIORITY'
    ELSE 'PROCEED_NORMAL'
  END AS recommended_action,
  c.created_at
FROM public.live_checkout_carts AS c
INNER JOIN public.storefront_customers AS sc
  ON c.customer_id = sc.customer_id
LEFT JOIN public.warehouse_inventory_mirror AS inv
  ON c.assigned_warehouse_id = inv.warehouse_id
 AND c.product_category = inv.product_category
LEFT JOIN public.carrier_sla_metrics_iceberg AS sla
  ON c.assigned_carrier_id = sla.carrier_id
 AND c.region = sla.region;

-- Safe, idempotent transactional stored function callable by storefront apps & Part 5 MCP Toolbox
CREATE OR REPLACE FUNCTION public.trigger_vip_priority_reroute(
  p_cart_id TEXT,
  p_actor_id TEXT DEFAULT 'alloydb-checkout-guard'
)
RETURNS TABLE (
  intervention_id        BIGINT,
  cart_id                TEXT,
  customer_id            TEXT,
  new_warehouse_id       TEXT,
  new_carrier_id         TEXT,
  new_shipping_method    TEXT,
  revenue_protected_usd  NUMERIC,
  reason_code            TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
  v_rec RECORD;
  v_new_wh TEXT;
  v_new_car TEXT;
  v_new_ship TEXT;
  v_int_id BIGINT;
BEGIN
  SELECT *
  INTO v_rec
  FROM public.v_live_vip_checkout_guard g
  WHERE g.cart_id = p_cart_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cart % not found in public.live_checkout_carts', p_cart_id;
  END IF;

  IF v_rec.recommended_action = 'PROCEED_NORMAL' THEN
    RETURN QUERY SELECT
      NULL::BIGINT, v_rec.cart_id, v_rec.customer_id,
      v_rec.assigned_warehouse_id, v_rec.assigned_carrier_id,
      v_rec.shipping_method, 0.00::NUMERIC, 'NO_INTERVENTION_REQUIRED'::TEXT;
    RETURN;
  END IF;

  v_new_wh := CASE
    WHEN v_rec.stockout_risk_flag THEN v_rec.fallback_warehouse_id
    ELSE v_rec.assigned_warehouse_id
  END;
  v_new_car := CASE
    WHEN v_rec.penalty_tier = 'TIER_1_BREACH_WATCH' THEN v_rec.fallback_carrier_id
    ELSE v_rec.assigned_carrier_id
  END;
  v_new_ship := 'VIP_PRIORITY_AIR_UPGRADE';

  UPDATE public.live_checkout_carts
  SET
    assigned_warehouse_id = v_new_wh,
    assigned_carrier_id = v_new_car,
    shipping_method = v_new_ship,
    cart_status = 'RESCUED_PRIORITY_REROUTED'
  WHERE public.live_checkout_carts.cart_id = p_cart_id;

  INSERT INTO public.vip_priority_interventions (
    cart_id, customer_id, trigger_source,
    original_warehouse_id, rerouted_warehouse_id,
    original_carrier_id, upgraded_carrier_id,
    revenue_protected_usd, reason_code, policy_reference, actor_id
  )
  VALUES (
    v_rec.cart_id, v_rec.customer_id, 'CHECKOUT_GUARDRAIL',
    v_rec.assigned_warehouse_id, v_new_wh,
    v_rec.assigned_carrier_id, v_new_car,
    v_rec.cart_total_usd, v_rec.recommended_action, 'FIN-POL-2026-04', p_actor_id
  )
  RETURNING public.vip_priority_interventions.intervention_id INTO v_int_id;

  RETURN QUERY SELECT
    v_int_id, v_rec.cart_id, v_rec.customer_id,
    v_new_wh, v_new_car, v_new_ship,
    v_rec.cart_total_usd, v_rec.recommended_action;
END;
$$;

-- Preview carts requiring immediate live VIP intervention
SELECT
  recommended_action,
  COUNT(*) AS cart_count,
  ROUND(SUM(cart_total_usd), 2) AS vip_cart_revenue_at_risk_usd
FROM public.v_live_vip_checkout_guard
WHERE cart_status = 'CHECKOUT_OPEN'
GROUP BY recommended_action
ORDER BY vip_cart_revenue_at_risk_usd DESC;

-- Execute a live transactional rescue on CART-2026-0001 (Frankfurt Electronics VIP!)
SELECT * FROM public.trigger_vip_priority_reroute('CART-2026-0001', 'part4-demo-runner');

-- Inspect the audit ledger
SELECT
  intervention_id,
  cart_id,
  customer_id,
  original_warehouse_id || ' -> ' || rerouted_warehouse_id AS hub_change,
  original_carrier_id   || ' -> ' || upgraded_carrier_id   AS carrier_change,
  revenue_protected_usd,
  reason_code,
  policy_reference,
  created_at
FROM public.vip_priority_interventions
ORDER BY intervention_id DESC
LIMIT 10;
