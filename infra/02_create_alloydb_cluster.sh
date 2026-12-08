#!/usr/bin/env bash
# Provisions an AlloyDB for PostgreSQL 18 cluster & primary instance with ALL
# lakehouse flags baked in at creation time (zero post-create restart needed!):
#   - password.enforce_complexity=on   (required for inbound Public IP)
#   - bigquery_fdw.enabled=on          (Pattern 1: Live Lakehouse Federation)
#   - alloydb_sync.enabled=on          (Pattern 2: Managed Sync, PG 18 only)
#   - google_columnar_engine.enabled=on
#   - google_columnar_engine.enable_iceberg_reads=on  (Pattern 3: USING iceberg)
#   - google_columnar_engine.memory_size_in_mb=<MB>
#
# Then retrieves the per-cluster `serviceAccountEmail` and grants the exact 5
# verified IAM roles required across all 3 patterns (`--condition=None`).
set -euo pipefail

if [[ -f ".env" ]]; then
  # shellcheck disable=SC1091
  source ".env"
fi

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID in .env or environment}"
REGION="${REGION:-us-central1}"
GCS_LAKEHOUSE_BUCKET="${GCS_LAKEHOUSE_BUCKET:?Set GCS_LAKEHOUSE_BUCKET in .env}"
ALLOYDB_CLUSTER_ID="${ALLOYDB_CLUSTER_ID:-auraretail-pg18-cluster}"
ALLOYDB_INSTANCE_ID="${ALLOYDB_INSTANCE_ID:-auraretail-pg18-primary}"
ALLOYDB_PASSWORD="${ALLOYDB_PASSWORD:?Set a strong ALLOYDB_PASSWORD in .env}"
ALLOYDB_NETWORK="${ALLOYDB_NETWORK:-default}"
ALLOYDB_SUBSCRIPTION_TYPE="${ALLOYDB_SUBSCRIPTION_TYPE:-STANDARD}"
ALLOYDB_CPU_COUNT="${ALLOYDB_CPU_COUNT:-2}"
ALLOYDB_COLUMNAR_MEM_MB="${ALLOYDB_COLUMNAR_MEM_MB:-1024}"

if [[ "${ALLOYDB_PASSWORD}" == "ChangeMe!2026#AuraRetail" ]]; then
  echo "WARNING: Using placeholder ALLOYDB_PASSWORD from .env.example — change it in .env for real deployments."
fi

DB_FLAGS="password.enforce_complexity=on"
DB_FLAGS+=",bigquery_fdw.enabled=on"
DB_FLAGS+=",alloydb_sync.enabled=on"
DB_FLAGS+=",google_columnar_engine.enabled=on"
DB_FLAGS+=",google_columnar_engine.enable_iceberg_reads=on"
DB_FLAGS+=",google_columnar_engine.memory_size_in_mb=${ALLOYDB_COLUMNAR_MEM_MB}"

echo "==> [1/3] Creating AlloyDB PostgreSQL 18 cluster '${ALLOYDB_CLUSTER_ID}' (${REGION}, subscription=${ALLOYDB_SUBSCRIPTION_TYPE})..."
if gcloud alloydb clusters describe "${ALLOYDB_CLUSTER_ID}" \
  --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Cluster '${ALLOYDB_CLUSTER_ID}' already exists; continuing."
else
  gcloud alloydb clusters create "${ALLOYDB_CLUSTER_ID}" \
    --project="${PROJECT_ID}" \
    --region="${REGION}" \
    --database-version=POSTGRES_18 \
    --network="${ALLOYDB_NETWORK}" \
    --password="${ALLOYDB_PASSWORD}" \
    --subscription-type="${ALLOYDB_SUBSCRIPTION_TYPE}"
fi

echo "==> [2/3] Creating primary instance '${ALLOYDB_INSTANCE_ID}' (${ALLOYDB_CPU_COUNT} vCPU, inbound public IPv4 for Auth Proxy)..."
echo "    Database flags: ${DB_FLAGS}"
if gcloud alloydb instances describe "${ALLOYDB_INSTANCE_ID}" \
  --cluster="${ALLOYDB_CLUSTER_ID}" --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Instance '${ALLOYDB_INSTANCE_ID}' already exists; ensuring lakehouse database flags are set..."
  gcloud alloydb instances update "${ALLOYDB_INSTANCE_ID}" \
    --cluster="${ALLOYDB_CLUSTER_ID}" \
    --region="${REGION}" \
    --project="${PROJECT_ID}" \
    --database-flags="${DB_FLAGS}"
else
  gcloud alloydb instances create "${ALLOYDB_INSTANCE_ID}" \
    --project="${PROJECT_ID}" \
    --cluster="${ALLOYDB_CLUSTER_ID}" \
    --region="${REGION}" \
    --instance-type=PRIMARY \
    --cpu-count="${ALLOYDB_CPU_COUNT}" \
    --assign-inbound-public-ip=ASSIGN_IPV4 \
    --database-flags="${DB_FLAGS}"
fi

echo "==> [3/3] Fetching per-cluster AlloyDB serviceAccountEmail & binding IAM roles..."
CLUSTER_SA=""
for ATTEMPT in 1 2 3 4 5; do
  CLUSTER_SA="$(gcloud beta alloydb clusters describe "${ALLOYDB_CLUSTER_ID}" \
    --region="${REGION}" \
    --project="${PROJECT_ID}" \
    --format="value(serviceAccountEmail)" 2>/dev/null || true)"
  if [[ -n "${CLUSTER_SA}" ]]; then
    break
  fi
  echo "    Waiting for cluster serviceAccountEmail (attempt ${ATTEMPT}/5)..."
  sleep 5
done

if [[ -z "${CLUSTER_SA}" ]]; then
  echo "ERROR: Could not retrieve serviceAccountEmail for cluster '${ALLOYDB_CLUSTER_ID}'." >&2
  echo "Check manually: gcloud beta alloydb clusters describe ${ALLOYDB_CLUSTER_ID} --region=${REGION} --project=${PROJECT_ID}" >&2
  exit 1
fi

echo "    Cluster Service Account: ${CLUSTER_SA}"
# Exact verified roles per AlloyDB docs (bigquery_fdw, alloydb_sync, USING iceberg):
# NOTE: Missing roles/bigquery.readSessionUser causes SILENT EMPTY RESULTS on bigquery_fdw!
CLUSTER_ROLES=(
  "roles/bigquery.dataViewer"
  "roles/bigquery.readSessionUser"
  "roles/bigquery.jobUser"
  "roles/biglake.viewer"
)
for ROLE in "${CLUSTER_ROLES[@]}"; do
  echo "    Cluster SA -> ${ROLE}"
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${CLUSTER_SA}" \
    --role="${ROLE}" \
    --condition=None \
    --quiet >/dev/null
done

if gcloud storage buckets describe "gs://${GCS_LAKEHOUSE_BUCKET}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "    Cluster SA -> roles/storage.objectViewer on gs://${GCS_LAKEHOUSE_BUCKET}"
  gcloud storage buckets add-iam-policy-binding "gs://${GCS_LAKEHOUSE_BUCKET}" \
    --member="serviceAccount:${CLUSTER_SA}" \
    --role="roles/storage.objectViewer" \
    --condition=None \
    --quiet >/dev/null
else
  echo "    Note: gs://${GCS_LAKEHOUSE_BUCKET} does not exist yet; run ./infra/03_prepare_euc_iceberg_catalog.sh next to create/bind it."
fi

INSTANCE_URI="projects/${PROJECT_ID}/locations/${REGION}/clusters/${ALLOYDB_CLUSTER_ID}/instances/${ALLOYDB_INSTANCE_ID}"
echo ""
echo "==> AlloyDB PostgreSQL 18 cluster & primary instance ready!"
echo "    Instance URI : ${INSTANCE_URI}"
echo "    Cluster SA   : ${CLUSTER_SA}"
echo "    Studio URL   : https://console.cloud.google.com/alloydb/locations/${REGION}/clusters/${ALLOYDB_CLUSTER_ID}/studio?project=${PROJECT_ID}"
echo "    Auth Proxy   : ./alloydb-auth-proxy \"${INSTANCE_URI}\" --public-ip --port=5432"
echo "    Next         : ./infra/03_prepare_euc_iceberg_catalog.sh"
