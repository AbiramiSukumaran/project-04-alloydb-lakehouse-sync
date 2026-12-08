---
type: knowledge-extension
title: AuraRetail AlloyDB Operational & Lakehouse Sync Context (Part 4)
description: Extends Part 2's auraretail-churn-context OKF v0.2 bundle with AlloyDB PostgreSQL 18 operational tables, synced mirrors, direct Iceberg tables, and Part 5 transactional guardrails.
status: active
verified: "2026-12-07"
sources:
  - sql/01_setup_operational_storefront.sql
  - sql/02_pattern1_bigquery_fdw.sql
  - sql/03_pattern2_alloydb_sync.sql
  - sql/04_pattern3_direct_iceberg_tam.sql
  - sql/05_part5_agent_ready_views.sql
---

# AlloyDB PostgreSQL 18 Operational Context (`auraretail-pg18-cluster`)

Copy this file into Part 2's `okf_bundle/` (under `assets/alloydb/`) to ground AI agents spanning BigQuery, Apache Iceberg, and live operational AlloyDB tables.

## Tables & Integration Layer Mapping

| AlloyDB Relation | Layer / Mechanism | Write Mode | Source of Truth |
|---|---|---|---|
| `public.storefront_customers` | Native OLTP heap | Read / Write | Live storefront profiles (`cust_tier_cd = 1` = Enterprise VIP) |
| `public.live_checkout_carts` | Native OLTP heap | Read / Write | Active shopping carts awaiting order placement |
| `public.vip_priority_interventions` | Native OLTP heap | Append / Audit | Immutable ledger of VIP reroutes citing `FIN-POL-2026-04` |
| `public.ft_vip_fulfillment_risk` | `bigquery_fdw` (`bigquery_server`) | Read-only (real-time) | BigQuery `auraretail_ds.v_vip_fulfillment_risk` |
| `public.ft_partner_shipments_iceberg` | `bigquery_fdw` (`bigquery_server`) | Read-only (real-time) | 4-part `auraretail_lakehouse.fulfillment.partner_shipments` |
| `public.vip_reroute_queue` | `alloydb_sync.import_bq_table` | **Writable local copy** | One-time snapshot of `v_vip_fulfillment_risk` with agent workflow columns |
| `public.warehouse_inventory_mirror` | `alloydb_sync.create_bq_sync_table` | Read-only (1h mirror) | 4-part `auraretail_lakehouse.fulfillment.warehouse_inventory` |
| `public.carrier_sla_metrics_iceberg` | `USING iceberg` + Columnar Engine | Read-only (cached) | `auraretail_lakehouse_euc` (`end-user` mode) |
| `public.historical_vip_fulfillment_log_iceberg` | `USING iceberg` + Columnar Engine | Read-only (cached) | `auraretail_lakehouse_euc` (`end-user` mode, append-only history) |
| `public.v_live_vip_checkout_guard` | Unified PostgreSQL View | Read-only | Joins live carts + 1h inventory mirror + Columnar Iceberg carrier SLA |

## Critical Agent Guardrails
1. **Never treat `cust_tier_cd` as ascending:** `1` = Enterprise VIP (highest), `2` = Gold, `3` = Standard.
2. **Never run raw `DROP TABLE` on `public.warehouse_inventory_mirror`:** Always use `SELECT alloydb_sync.delete_bq_sync_table('public.warehouse_inventory_mirror');`.
3. **Never write to `USING iceberg` tables:** Direct Iceberg tables are strictly read-only (`SELECT` only).
4. **Refresh columnar cache after external appends:** Run `SELECT google_columnar_engine_refresh('<table_name>');` so cached `ColumnarScan` queries reflect new Iceberg snapshots.
5. **Respect `FIN-POL-2026-04`:** `'Beauty'` items are excluded from 30-day VIP refund exception rules; call `public.trigger_vip_priority_reroute(cart_id, actor_id)` for auditable checkout rescues.
