#!/usr/bin/env bash
# Enables required Google Cloud APIs, configures Private Services Access (VPC
# peering for AlloyDB if not already present), and binds least-privilege user
# IAM roles with `--condition=None`.
set -euo pipefail

if [[ -f ".env" ]]; then
  # shellcheck disable=SC1091
  source ".env"
fi

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID in .env or environment}"
PRINCIPAL_EMAIL="${PRINCIPAL_EMAIL:?Set PRINCIPAL_EMAIL (e.g., user:you@example.com)}"
ALLOYDB_NETWORK="${ALLOYDB_NETWORK:-default}"
ALLOYDB_PSA_RANGE_NAME="${ALLOYDB_PSA_RANGE_NAME:-auraretail-alloydb-psa-range}"

echo "==> Setting active project: ${PROJECT_ID}"
gcloud config set project "${PROJECT_ID}"

echo "==> [1/3] Enabling required Google Cloud APIs..."
gcloud services enable \
  alloydb.googleapis.com \
  compute.googleapis.com \
  servicenetworking.googleapis.com \
  cloudresourcemanager.googleapis.com \
  bigquery.googleapis.com \
  bigquerystorage.googleapis.com \
  biglake.googleapis.com \
  storage.googleapis.com \
  dataplex.googleapis.com \
  serviceusage.googleapis.com

echo "==> [2/3] Checking Private Services Access (servicenetworking VPC peering) on '${ALLOYDB_NETWORK}'..."
EXISTING_PEERING="$(gcloud services vpc-peerings list \
  --network="${ALLOYDB_NETWORK}" \
  --service=servicenetworking.googleapis.com \
  --project="${PROJECT_ID}" \
  --format="value(peering)" 2>/dev/null || true)"

if [[ -n "${EXISTING_PEERING}" ]]; then
  echo "    VPC peering already configured on '${ALLOYDB_NETWORK}' (${EXISTING_PEERING}); skipping allocation."
else
  if gcloud compute addresses describe "${ALLOYDB_PSA_RANGE_NAME}" \
    --global --project="${PROJECT_ID}" >/dev/null 2>&1; then
    echo "    Address range '${ALLOYDB_PSA_RANGE_NAME}' already exists; reusing."
  else
    echo "    Allocating /16 internal IP range '${ALLOYDB_PSA_RANGE_NAME}' for AlloyDB..."
    gcloud compute addresses create "${ALLOYDB_PSA_RANGE_NAME}" \
      --global \
      --purpose=VPC_PEERING \
      --prefix-length=16 \
      --network="${ALLOYDB_NETWORK}" \
      --project="${PROJECT_ID}" \
      --description="Private Services Access range for AlloyDB PostgreSQL 18 (AuraRetail Part 4)"
  fi

  echo "    Connecting VPC peering to servicenetworking.googleapis.com..."
  gcloud services vpc-peerings connect \
    --service=servicenetworking.googleapis.com \
    --ranges="${ALLOYDB_PSA_RANGE_NAME}" \
    --network="${ALLOYDB_NETWORK}" \
    --project="${PROJECT_ID}"
fi

echo "==> [3/3] Binding least-privilege user IAM roles to ${PRINCIPAL_EMAIL}..."
USER_ROLES=(
  "roles/alloydb.admin"
  "roles/alloydb.databaseUser"
  "roles/biglake.admin"
  "roles/bigquery.dataViewer"
  "roles/bigquery.jobUser"
  "roles/serviceusage.serviceUsageConsumer"
)
for ROLE in "${USER_ROLES[@]}"; do
  echo "    User -> ${ROLE}"
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="${PRINCIPAL_EMAIL}" \
    --role="${ROLE}" \
    --condition=None \
    --quiet >/dev/null
done

echo ""
echo "==> Project 4 APIs, Private Services Access, and User IAM configured cleanly!"
echo "    Next: ./infra/02_create_alloydb_cluster.sh"
