#!/usr/bin/env bash
# Safe cleanup for Project 4 ONLY.
# Deletes the AlloyDB PG 18 primary instance, cluster, and companion `end-user`
# BigLake catalog (`auraretail_lakehouse_euc`) + `/euc_warehouse/` GCS prefix.
#
# PRESERVES:
#   - Part 1 BigQuery dataset (`auraretail_ds`)
#   - Part 2 Knowledge Catalog assets & Context Sets
#   - Part 3 `auraretail_lakehouse` (`vended-credentials`) catalog & `/warehouse/`
#
# TIP: Keep AlloyDB running if moving directly into Part 5 (ADK + MCP Toolbox Java)!
set -euo pipefail

if [[ -f ".env" ]]; then
  # shellcheck disable=SC1091
  source ".env"
fi

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID in .env or environment}"
REGION="${REGION:-us-central1}"
GCS_LAKEHOUSE_BUCKET="${GCS_LAKEHOUSE_BUCKET:-}"
EUC_LAKEHOUSE_CATALOG_ID="${EUC_LAKEHOUSE_CATALOG_ID:-auraretail_lakehouse_euc}"
ICEBERG_NAMESPACE="${ICEBERG_NAMESPACE:-fulfillment}"
ALLOYDB_CLUSTER_ID="${ALLOYDB_CLUSTER_ID:-auraretail-pg18-cluster}"
ALLOYDB_INSTANCE_ID="${ALLOYDB_INSTANCE_ID:-auraretail-pg18-primary}"

echo "==> WARNING: This deletes Project 4 AlloyDB cluster '${ALLOYDB_CLUSTER_ID}' and companion catalog '${EUC_LAKEHOUSE_CATALOG_ID}'."
echo "    (Parts 1–3 resources — auraretail_ds, Knowledge Catalog, auraretail_lakehouse — are preserved.)"
read -r -p "Continue? [y/N] " CONFIRM
if [[ ! "${CONFIRM}" =~ ^[Yy]$ ]]; then
  echo "Aborted."
  exit 0
fi

echo "==> [1/4] Deleting AlloyDB primary instance '${ALLOYDB_INSTANCE_ID}'..."
if gcloud alloydb instances describe "${ALLOYDB_INSTANCE_ID}" \
  --cluster="${ALLOYDB_CLUSTER_ID}" --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud alloydb instances delete "${ALLOYDB_INSTANCE_ID}" \
    --cluster="${ALLOYDB_CLUSTER_ID}" \
    --region="${REGION}" \
    --project="${PROJECT_ID}" \
    --quiet
else
  echo "    Instance already absent; skipping."
fi

echo "==> [2/4] Deleting AlloyDB cluster '${ALLOYDB_CLUSTER_ID}'..."
if gcloud alloydb clusters describe "${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud alloydb clusters delete "${ALLOYDB_CLUSTER_ID}" \
    --region="${REGION}" \
    --project="${PROJECT_ID}" \
    --force \
    --quiet
else
  echo "    Cluster already absent; skipping."
fi

echo "==> [3/4] Deleting companion end-user BigLake catalog '${EUC_LAKEHOUSE_CATALOG_ID}'..."
if gcloud biglake iceberg catalogs describe "${EUC_LAKEHOUSE_CATALOG_ID}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  for TBL in carrier_sla_metrics historical_vip_fulfillment_log; do
    gcloud biglake iceberg tables delete "${TBL}" \
      --namespace="${ICEBERG_NAMESPACE}" \
      --catalog="${EUC_LAKEHOUSE_CATALOG_ID}" \
      --project="${PROJECT_ID}" \
      --quiet 2>/dev/null || true
  done
  gcloud biglake iceberg namespaces delete "${ICEBERG_NAMESPACE}" \
    --catalog="${EUC_LAKEHOUSE_CATALOG_ID}" \
    --project="${PROJECT_ID}" \
    --quiet 2>/dev/null || true
  gcloud biglake iceberg catalogs delete "${EUC_LAKEHOUSE_CATALOG_ID}" \
    --project="${PROJECT_ID}" \
    --quiet 2>/dev/null || echo "    Note: catalog still has objects; delete any extra tables first."
else
  echo "    Catalog already absent; skipping."
fi

echo "==> [4/4] Removing companion /euc_warehouse/ prefix in GCS (preserving Part 3 /warehouse/)..."
if [[ -n "${GCS_LAKEHOUSE_BUCKET}" ]]; then
  gcloud storage rm -r "gs://${GCS_LAKEHOUSE_BUCKET}/euc_warehouse/**" --project="${PROJECT_ID}" 2>/dev/null || true
fi

echo "==> Project 4 cleanup complete!"
