#!/usr/bin/env bash
# Creates a lightweight companion BigLake Iceberg REST Catalog in `end-user`
# credential mode (`auraretail_lakehouse_euc`) and seeds clean, append-only,
# un-migrated Apache Iceberg tables via PyIceberg (~10 seconds!).
#
# Why? AlloyDB's direct `USING iceberg` Preview currently supports ONLY
# `end-user` credential mode (not `vended-credentials`) and un-migrated schemas
# without Iceberg v2 delete files. Project 3's `auraretail_lakehouse` (vended
# credentials + schema evolution) stays untouched and is queried live via
# Pattern 1 (`bigquery_fdw`) and Pattern 2 (`alloydb_sync`)!
set -euo pipefail

if [[ -f ".env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source ".env"
  set +a
fi

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID in .env or environment}"
REGION="${REGION:-us-central1}"
BQ_DATASET="${BQ_DATASET:-auraretail_ds}"
BQ_LOCATION="${BQ_LOCATION:-US}"
LAKEHOUSE_CATALOG_ID="${LAKEHOUSE_CATALOG_ID:-auraretail_lakehouse}"
GCS_LAKEHOUSE_BUCKET="${GCS_LAKEHOUSE_BUCKET:?Set GCS_LAKEHOUSE_BUCKET in .env}"
EUC_LAKEHOUSE_CATALOG_ID="${EUC_LAKEHOUSE_CATALOG_ID:-auraretail_lakehouse_euc}"
EUC_PRIMARY_LOCATION="${EUC_PRIMARY_LOCATION:-us}"
ICEBERG_NAMESPACE="${ICEBERG_NAMESPACE:-fulfillment}"
ALLOYDB_CLUSTER_ID="${ALLOYDB_CLUSTER_ID:-auraretail-pg18-cluster}"
PRINCIPAL_EMAIL="${PRINCIPAL_EMAIL:?Set PRINCIPAL_EMAIL (e.g., user:you@example.com)}"

echo "==> [1/5] Verifying GCS warehouse bucket gs://${GCS_LAKEHOUSE_BUCKET} (${BQ_LOCATION})..."
if gcloud storage buckets describe "gs://${GCS_LAKEHOUSE_BUCKET}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Reusing existing bucket gs://${GCS_LAKEHOUSE_BUCKET} (writing companion tables under /euc_warehouse/)."
else
  gcloud storage buckets create "gs://${GCS_LAKEHOUSE_BUCKET}" \
    --project="${PROJECT_ID}" \
    --location="${BQ_LOCATION}" \
    --uniform-bucket-level-access
fi

echo "==> Ensuring bucket IAM for end-user seeding & AlloyDB cluster SA reads..."
gcloud storage buckets add-iam-policy-binding "gs://${GCS_LAKEHOUSE_BUCKET}" \
  --member="${PRINCIPAL_EMAIL}" \
  --role="roles/storage.objectUser" \
  --condition=None \
  --quiet >/dev/null

CLUSTER_SA="$(gcloud beta alloydb clusters describe "${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" --project="${PROJECT_ID}" \
  --format="value(serviceAccountEmail)" 2>/dev/null || true)"
if [[ -n "${CLUSTER_SA}" ]]; then
  gcloud storage buckets add-iam-policy-binding "gs://${GCS_LAKEHOUSE_BUCKET}" \
    --member="serviceAccount:${CLUSTER_SA}" \
    --role="roles/storage.objectViewer" \
    --condition=None \
    --quiet >/dev/null
  echo "    Granted roles/storage.objectViewer to AlloyDB Cluster SA (${CLUSTER_SA})."
fi

echo "==> [2/5] Creating companion BigLake Iceberg REST Catalog '${EUC_LAKEHOUSE_CATALOG_ID}' (credential-mode=end-user)..."
if gcloud biglake iceberg catalogs describe "${EUC_LAKEHOUSE_CATALOG_ID}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Catalog '${EUC_LAKEHOUSE_CATALOG_ID}' already exists; continuing."
else
  gcloud biglake iceberg catalogs create "${EUC_LAKEHOUSE_CATALOG_ID}" \
    --project="${PROJECT_ID}" \
    --catalog-type=biglake \
    --primary-location="${EUC_PRIMARY_LOCATION}" \
    --default-location="gs://${GCS_LAKEHOUSE_BUCKET}/euc_warehouse" \
    --credential-mode=end-user \
    --description="AuraRetail Part 4 companion end-user BigLake catalog for AlloyDB USING iceberg"
fi

if gcloud biglake iceberg namespaces describe "${ICEBERG_NAMESPACE}" \
  --catalog="${EUC_LAKEHOUSE_CATALOG_ID}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Namespace '${ICEBERG_NAMESPACE}' already exists."
else
  gcloud biglake iceberg namespaces create "${ICEBERG_NAMESPACE}" \
    --catalog="${EUC_LAKEHOUSE_CATALOG_ID}" \
    --project="${PROJECT_ID}"
fi

echo "==> [3/5] Generating deterministic operational storefront & append-only Iceberg CSVs..."
python3 data/generate_storefront_ops_data.py --output-dir data/generated --seed 42

echo "==> [4/5] Seeding clean append-only Apache Iceberg tables via PyIceberg (end-user mode)..."
python3 scripts/01_seed_euc_iceberg_table.py --data-dir data/generated

echo "==> Verifying tables exist in '${EUC_LAKEHOUSE_CATALOG_ID}.${ICEBERG_NAMESPACE}'..."
gcloud biglake iceberg tables list \
  --namespace="${ICEBERG_NAMESPACE}" \
  --catalog="${EUC_LAKEHOUSE_CATALOG_ID}" \
  --project="${PROJECT_ID}"

echo "==> [5/5] Materializing 3-part BigQuery serving tables for Pattern 2 (alloydb_sync)..."
# alloydb_sync uses the BigQuery Storage Read API (rejects logical views) and
# requires 3-part `project.dataset.table` names (rejects 4-part Catalog.Namespace).
sed \
  -e "s/{{PROJECT_ID}}/${PROJECT_ID}/g" \
  -e "s/{{BQ_DATASET}}/${BQ_DATASET}/g" \
  -e "s/{{LAKEHOUSE_CATALOG_ID}}/${LAKEHOUSE_CATALOG_ID}/g" \
  -e "s/{{ICEBERG_NAMESPACE}}/${ICEBERG_NAMESPACE}/g" \
  sql/00_bq_materialize_sync_sources.sql | bq query --project_id="${PROJECT_ID}" --use_legacy_sql=false

echo ""
echo "==> Companion end-user Iceberg catalog & BigQuery sync serving tables ready!"
echo "    Catalog URI pattern: bl://projects/${PROJECT_ID}/catalogs/${EUC_LAKEHOUSE_CATALOG_ID}/databases/${ICEBERG_NAMESPACE}/tables/<table_name>"
echo "    NOTE: AlloyDB URI uses 'databases/' (not 'namespaces/')."
