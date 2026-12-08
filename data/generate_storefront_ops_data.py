#!/usr/bin/env python3
"""Zero-dependency deterministic data generator for Project 4 (AlloyDB Lakehouse Federation & Sync).

Generates two groups of aligned AuraRetail datasets using only Python's standard library:
  1. Operational Storefront Data (loaded into AlloyDB OLTP heap tables):
     - `storefront_customers.csv` (120 active storefront accounts matching `CUST-000001..CUST-005000`,
       highlighting Enterprise VIPs with `cust_tier_cd = 1` per Part 2's glossary).
     - `live_checkout_carts.csv` (40 active checkout carts — including VIP carts routed to
       stockout hubs `WH-EU-FRA` and `WH-APAC-SIN` and breach-watch carriers `CAR-EUROFAST`
       and `CAR-APACX` so live checkout rescue queries fire deterministically!).
  2. Clean Append-Only Lakehouse Data (seeded into the companion `end-user` BigLake catalog
     for AlloyDB direct `USING iceberg` + Columnar Engine reads — zero delete files, zero
     schema evolution):
     - `carrier_sla_metrics_euc.csv` (16 rows: 4 carriers x 4 regions, aligned with Part 3).
     - `historical_vip_fulfillment_log.csv` (5,000 append-only historical fulfillment records
       spanning 2025–2026 to showcase AlloyDB Columnar Engine `Custom Scan (ColumnarScan)`).

Usage:
  python3 data/generate_storefront_ops_data.py --output-dir data/generated --seed 42
"""

from __future__ import annotations

import argparse
import csv
import random
from datetime import datetime, timedelta
from pathlib import Path

REGIONS = ["North America", "Europe", "APAC", "LATAM"]
CATEGORIES = ["Apparel", "Electronics", "Home_Living", "Beauty", "Footwear", "Accessories"]

WAREHOUSES_BY_REGION = {
    "North America": [("WH-NA-ORD", "WH-NA-LAX"), ("WH-NA-LAX", "WH-NA-ORD")],
    "Europe": [("WH-EU-FRA", "WH-EU-AMS"), ("WH-EU-AMS", "WH-EU-FRA")],
    "APAC": [("WH-APAC-SIN", "WH-APAC-TYO"), ("WH-APAC-TYO", "WH-APAC-SIN")],
    "LATAM": [("WH-LATAM-GRU", "WH-LATAM-MEX"), ("WH-LATAM-MEX", "WH-LATAM-GRU")],
}

CARRIERS = [
    ("CAR-EUROFAST", "EuroFast Freight Logistics"),
    ("CAR-APACX", "APAC Express Cargo"),
    ("CAR-SKYLINE", "SkyLine Global Parcel"),
    ("CAR-METROHAUL", "MetroHaul Regional Direct"),
]

BACKUP_CARRIER = {
    "Europe": "CAR-SKYLINE",
    "APAC": "CAR-SKYLINE",
    "North America": "CAR-METROHAUL",
    "LATAM": "CAR-SKYLINE",
}

FIRST_NAMES = [
    "Elena", "Marcus", "Priya", "Kenji", "Sofia", "Liam", "Amara", "Mateo",
    "Hannah", "Arjun", "Claire", "Lucas", "Mei", "Daniel", "Nadia", "Carlos",
]
LAST_NAMES = [
    "Vance", "Lindqvist", "Nair", "Tanaka", "Rossi", "OConnor", "Mensah", "Silva",
    "Weber", "Patel", "Moreau", "Kim", "Chen", "Brooks", "Alvarez", "Santos",
]


def dump_csv(path: Path, header: list[str], rows: list[list]) -> None:
    with path.open("w", newline="", encoding="utf-8") as f:
        writer = csv.writer(f)
        writer.writerow(header)
        writer.writerows(rows)


def generate_data(output_dir: Path, history_rows: int, seed: int) -> None:
    rng = random.Random(seed)
    output_dir.mkdir(parents=True, exist_ok=True)
    anchor_ts = datetime(2026, 11, 15, 14, 30, 0)

    # ------------------------------------------------------------------
    # 1. storefront_customers.csv (120 operational customer profiles)
    # ------------------------------------------------------------------
    customers: list[list] = []
    for i in range(1, 121):
        cust_id = f"CUST-{i:06d}"
        name = f"{FIRST_NAMES[(i - 1) % len(FIRST_NAMES)]} {LAST_NAMES[((i - 1) * 3) % len(LAST_NAMES)]}"
        tier_cd = 1 if i <= 48 else (2 if i <= 88 else 3)
        region = REGIONS[(i - 1) % len(REGIONS)]
        email = f"customer{i:04d}@auraretail-demo.example"
        concierge_flag = "true" if tier_cd == 1 else "false"
        ltv = round(rng.uniform(4200, 28500), 2) if tier_cd == 1 else (
            round(rng.uniform(1200, 4100), 2) if tier_cd == 2 else round(rng.uniform(120, 1150), 2)
        )
        customers.append([cust_id, name, email, tier_cd, region, concierge_flag, ltv])

    dump_csv(
        output_dir / "storefront_customers.csv",
        ["customer_id", "full_name", "contact_email", "cust_tier_cd", "home_region", "vip_concierge_enabled", "lifetime_value_usd"],
        customers,
    )

    # ------------------------------------------------------------------
    # 2. live_checkout_carts.csv (40 active checkout carts)
    #    First 14 carts deliberately hit high-risk VIP lanes so live
    #    checkout rescue demonstrations return immediate high-impact rows.
    # ------------------------------------------------------------------
    featured_risk_lanes = [
        ("Europe", "WH-EU-FRA", "WH-EU-AMS", "CAR-EUROFAST", "Electronics"),
        ("Europe", "WH-EU-FRA", "WH-EU-AMS", "CAR-EUROFAST", "Footwear"),
        ("APAC", "WH-APAC-SIN", "WH-APAC-TYO", "CAR-APACX", "Electronics"),
        ("APAC", "WH-APAC-SIN", "WH-APAC-TYO", "CAR-APACX", "Apparel"),
        ("North America", "WH-NA-LAX", "WH-NA-ORD", "CAR-METROHAUL", "Electronics"),
    ]
    carts: list[list] = []
    for idx in range(1, 41):
        cart_id = f"CART-2026-{idx:04d}"
        if idx <= 14:
            cust_id = f"CUST-{idx:06d}"  # Enterprise VIP (tier 1)
            region, wh_id, alt_wh, carrier_id, category = featured_risk_lanes[(idx - 1) % len(featured_risk_lanes)]
            cart_total = round(rng.uniform(680.0, 3850.0), 2)
            qty = rng.randint(1, 4)
            shipping_tier = "STANDARD_EXPRESS"
        else:
            cust_idx = rng.randint(15, 120)
            cust_id = f"CUST-{cust_idx:06d}"
            region = REGIONS[(cust_idx - 1) % len(REGIONS)]
            wh_id, alt_wh = rng.choice(WAREHOUSES_BY_REGION[region])
            carrier_id = rng.choice([c[0] for c in CARRIERS])
            category = rng.choice(CATEGORIES)
            cart_total = round(rng.uniform(95.0, 1450.0), 2)
            qty = rng.randint(1, 3)
            shipping_tier = rng.choice(["STANDARD", "STANDARD_EXPRESS", "PRIORITY_AIR"])

        created_ts = (anchor_ts - timedelta(minutes=rng.randint(1, 55))).strftime("%Y-%m-%d %H:%M:%S")
        carts.append([
            cart_id,
            cust_id,
            region,
            wh_id,
            alt_wh,
            carrier_id,
            BACKUP_CARRIER[region],
            category,
            qty,
            cart_total,
            shipping_tier,
            "CHECKOUT_OPEN",
            created_ts,
        ])

    dump_csv(
        output_dir / "live_checkout_carts.csv",
        [
            "cart_id",
            "customer_id",
            "region",
            "assigned_warehouse_id",
            "fallback_warehouse_id",
            "assigned_carrier_id",
            "fallback_carrier_id",
            "product_category",
            "item_qty",
            "cart_total_usd",
            "shipping_method",
            "cart_status",
            "created_at",
        ],
        carts,
    )

    # ------------------------------------------------------------------
    # 3. carrier_sla_metrics_euc.csv (16 rows, matches Part 3 exact schema)
    # ------------------------------------------------------------------
    carrier_rows: list[list] = []
    for carrier_id, carrier_name in CARRIERS:
        for region in REGIONS:
            if (carrier_id == "CAR-EUROFAST" and region == "Europe") or (
                carrier_id == "CAR-APACX" and region == "APAC"
            ):
                contract_sla = 3
                on_time_pct = round(rng.uniform(74.5, 81.2), 2)
                damage_pct = round(rng.uniform(3.8, 6.2), 2)
                avg_delay_hrs = round(rng.uniform(28.0, 44.0), 1)
                penalty_tier = "TIER_1_BREACH_WATCH"
            else:
                contract_sla = 2 if carrier_id in ("CAR-SKYLINE", "CAR-METROHAUL") else 3
                on_time_pct = round(rng.uniform(91.5, 97.4), 2)
                damage_pct = round(rng.uniform(0.4, 1.6), 2)
                avg_delay_hrs = round(rng.uniform(3.2, 11.5), 1)
                penalty_tier = "COMPLIANT"

            carrier_rows.append([
                carrier_id,
                carrier_name,
                region,
                contract_sla,
                on_time_pct,
                damage_pct,
                avg_delay_hrs,
                penalty_tier,
                "2026-Q3",
                "2026-10-31 18:00:00",
            ])

    dump_csv(
        output_dir / "carrier_sla_metrics_euc.csv",
        [
            "carrier_id",
            "carrier_name",
            "region",
            "contract_sla_days",
            "on_time_rate_pct",
            "damage_claim_rate_pct",
            "avg_delay_hours",
            "penalty_tier",
            "effective_quarter",
            "last_audited_at",
        ],
        carrier_rows,
    )

    # ------------------------------------------------------------------
    # 4. historical_vip_fulfillment_log.csv (append-only Parquet for ColumnarScan)
    # ------------------------------------------------------------------
    hist_start = datetime(2025, 1, 1, 0, 0, 0)
    hist_rows: list[list] = []
    for i in range(1, history_rows + 1):
        event_id = f"HFL-{i:07d}"
        cust_id = f"CUST-{rng.randint(1, 120):06d}"
        region = rng.choice(REGIONS)
        wh_id, _ = rng.choice(WAREHOUSES_BY_REGION[region])
        carrier_id = rng.choice([c[0] for c in CARRIERS])
        category = rng.choice(CATEGORIES)
        is_risk_lane = (carrier_id == "CAR-EUROFAST" and region == "Europe") or (
            carrier_id == "CAR-APACX" and region == "APAC"
        )
        breach_prob = 0.28 if is_risk_lane else 0.05
        sla_breached = rng.random() < breach_prob
        delay_hrs = round(rng.uniform(12.0, 72.0), 1) if sla_breached else round(rng.uniform(0.0, 6.0), 1)
        order_value = round(rng.uniform(180.0, 3600.0), 2)
        refund_issued = sla_breached and (rng.random() < 0.35) and category != "Beauty"
        refund_usd = round(order_value * rng.uniform(0.25, 1.0), 2) if refund_issued else 0.0
        event_dt = hist_start + timedelta(minutes=rng.randint(0, 650 * 24 * 60))
        hist_rows.append([
            event_id,
            cust_id,
            region,
            wh_id,
            carrier_id,
            category,
            order_value,
            "true" if sla_breached else "false",
            delay_hrs,
            "true" if refund_issued else "false",
            refund_usd,
            event_dt.strftime("%Y-%m-%d"),
            event_dt.strftime("%Y-%m-%d %H:%M:%S"),
        ])

    dump_csv(
        output_dir / "historical_vip_fulfillment_log.csv",
        [
            "event_id",
            "customer_id",
            "region",
            "warehouse_id",
            "carrier_id",
            "product_category",
            "order_value_usd",
            "sla_breached",
            "delay_hours",
            "refund_issued",
            "refund_amount_usd",
            "event_date",
            "event_ts",
        ],
        hist_rows,
    )

    print(
        f"Generated Project 4 datasets in {output_dir}: "
        f"storefront_customers={len(customers)}, live_checkout_carts={len(carts)}, "
        f"carrier_sla_metrics_euc={len(carrier_rows)}, historical_vip_fulfillment_log={len(hist_rows)}"
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="Generate AuraRetail Part 4 operational & Iceberg CSVs.")
    parser.add_argument("--output-dir", default="data/generated", help="Output directory (default: data/generated)")
    parser.add_argument("--history-rows", type=int, default=5000, help="Historical Iceberg log rows (default: 5000)")
    parser.add_argument("--seed", type=int, default=42, help="Deterministic random seed (default: 42)")
    args = parser.parse_args()
    generate_data(Path(args.output_dir), args.history_rows, args.seed)


if __name__ == "__main__":
    main()
