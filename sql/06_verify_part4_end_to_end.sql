-- =============================================================================
-- Project 4 — SQL 06: Pure-SQL End-to-End Verification & Latency Benchmark
-- =============================================================================
-- Runs directly inside AlloyDB Studio UI (or psql) with ZERO AlloyDB Auth Proxy
-- and ZERO local Python required — works identically from any browser, OS, or
-- IDE!
--
-- Measures live execution latency (via `clock_timestamp()`) and verifies:
--   1. Pattern 1 (`bigquery_fdw`)   — live zero-copy pushdown query via BigQuery
--   2. Pattern 2 (`alloydb_sync`)   — local 1-hour mirror & writable reroute queue
--   3. Pattern 3 (`USING iceberg`)  — Columnar Engine status (`USABLE`) and
--                                     `Custom Scan (ColumnarScan)` execution plan
--   4. Unified Checkout Guard View  — OLTP + Sync Mirror + Columnar Iceberg join
--   5. VIP Priority Interventions   — audited revenue protected (`FIN-POL-2026-04`)
-- =============================================================================

CREATE OR REPLACE FUNCTION public.verify_part4_end_to_end()
RETURNS TABLE (
  pattern_surface   TEXT,
  storage_or_cache  TEXT,
  latency_ms        NUMERIC,
  result_rows       BIGINT,
  notes             TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
  v_t0               TIMESTAMPTZ;
  v_rows             BIGINT;
  v_has_reroute_col  BOOLEAN;
  v_col_status       TEXT;
  v_plan             TEXT := '';
  v_plan_line        TEXT;
  v_rev_protected    NUMERIC;
BEGIN
  -- 1. Pattern 1 — bigquery_fdw (live BigQuery view)
  v_t0 := clock_timestamp();
  SELECT COUNT(*) INTO v_rows
  FROM (
    SELECT fulfillment_action_tier, COUNT(*)
    FROM public.ft_vip_fulfillment_risk
    GROUP BY fulfillment_action_tier
  ) sub;
  pattern_surface  := '1. bigquery_fdw (live view)';
  storage_or_cache := 'Zero-copy (via BQ)';
  latency_ms       := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);
  result_rows      := v_rows;
  notes            := 'Real-time';
  RETURN NEXT;

  -- 2a. Pattern 2 — alloydb_sync periodic 1-hour mirror (local AlloyDB heap)
  v_t0 := clock_timestamp();
  SELECT COUNT(*) INTO v_rows
  FROM public.warehouse_inventory_mirror
  WHERE stockout_risk_flag = TRUE;
  pattern_surface  := '2a. alloydb_sync (1h mirror)';
  storage_or_cache := 'Local AlloyDB heap';
  latency_ms       := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);
  result_rows      := v_rows;
  notes            := 'Read-only mirror';
  RETURN NEXT;

  -- 2b. Pattern 2 — alloydb_sync one-time writable queue
  SELECT EXISTS (
    SELECT 1
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'vip_reroute_queue'
      AND column_name = 'reroute_status'
  ) INTO v_has_reroute_col;

  v_t0 := clock_timestamp();
  IF v_has_reroute_col THEN
    EXECUTE 'SELECT COUNT(*) FROM (SELECT reroute_status FROM public.vip_reroute_queue GROUP BY reroute_status) sub'
      INTO v_rows;
    notes := 'Writable copy (reroute_status updated)';
  ELSE
    SELECT COUNT(*) INTO v_rows FROM public.vip_reroute_queue;
    notes := 'Writable copy (imported)';
  END IF;
  pattern_surface  := '2b. alloydb_sync (writable queue)';
  storage_or_cache := 'Local AlloyDB heap';
  latency_ms       := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);
  result_rows      := v_rows;
  RETURN NEXT;

  -- 3. Pattern 3 — USING iceberg + Columnar Engine (`ColumnarScan`)
  SELECT COALESCE(MAX(g.status), 'NOT_POPULATED')
  INTO v_col_status
  FROM g_columnar_relations AS g
  WHERE g.relation_name = 'historical_vip_fulfillment_log_iceberg';

  v_t0 := clock_timestamp();
  SELECT COUNT(*) INTO v_rows
  FROM (
    SELECT region, carrier_id, COUNT(*), ROUND(SUM(refund_amount_usd)::NUMERIC, 2)
    FROM public.historical_vip_fulfillment_log_iceberg
    WHERE event_date >= DATE '2025-06-01'
    GROUP BY region, carrier_id
  ) sub;
  latency_ms := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);

  FOR v_plan_line IN
    EXECUTE 'EXPLAIN (COSTS OFF) SELECT region, carrier_id, COUNT(*), ROUND(SUM(refund_amount_usd)::NUMERIC, 2) FROM public.historical_vip_fulfillment_log_iceberg WHERE event_date >= DATE ''2025-06-01'' GROUP BY region, carrier_id'
  LOOP
    v_plan := v_plan || v_plan_line || chr(10);
  END LOOP;

  pattern_surface  := '3. USING iceberg (Columnar Engine)';
  storage_or_cache := 'status=' || v_col_status;
  result_rows      := v_rows;
  notes            := CASE WHEN position('ColumnarScan' IN v_plan) > 0 THEN 'ColumnarScan=YES' ELSE 'ColumnarScan=NO' END;
  RETURN NEXT;

  -- 4. Unified Checkout Guard View (OLTP + Sync Mirror + Columnar Iceberg)
  v_t0 := clock_timestamp();
  SELECT COUNT(*) INTO v_rows
  FROM (
    SELECT recommended_action, COUNT(*), ROUND(SUM(cart_total_usd), 2)
    FROM public.v_live_vip_checkout_guard
    GROUP BY recommended_action
  ) sub;
  pattern_surface  := '4. Unified Checkout Guard View';
  storage_or_cache := 'OLTP + Sync + Iceberg';
  latency_ms       := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);
  result_rows      := v_rows;
  notes            := 'Part 5 MCP ready';
  RETURN NEXT;

  -- 5. VIP Priority Interventions Audit Ledger
  v_t0 := clock_timestamp();
  SELECT COUNT(*), COALESCE(SUM(revenue_protected_usd), 0)
  INTO v_rows, v_rev_protected
  FROM public.vip_priority_interventions;
  pattern_surface  := '5. VIP Priority Interventions';
  storage_or_cache := 'Local OLTP audit ledger';
  latency_ms       := ROUND((EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000.0)::NUMERIC, 2);
  result_rows      := v_rows;
  notes            := 'Revenue protected: $' || TRIM(TO_CHAR(v_rev_protected, '999,999,990.00'));
  RETURN NEXT;
END;
$$;

-- Run the full side-by-side verification & latency summary right inside AlloyDB Studio UI!
SELECT * FROM public.verify_part4_end_to_end();
