#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-sc200-vivado-buil}"
EU_ZONE="${GCP_EU_ZONE:-europe-west1-b}"
EU_INSTANCE="${GCP_EU_INSTANCE:-nanowire-eu-recorder}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-multiday-e2e}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-c3-standard-8}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SNAP_DIR="${REPO_DIR}/data/eu_clean_snapshot"
TARBALL="/tmp/nanowire-multiday.tar.gz"

echo "=========================================================="
echo "  NANOWIRE GCP 5-DAY PRODUCTION LIFECYCLE E2E TEST"
echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
echo "=========================================================="

mkdir -p "${SNAP_DIR}"
echo "[1/4] Fetching clean live snapshot from ${EU_INSTANCE} (${EU_ZONE})..."
gcloud compute scp \
  --project="${PROJECT_ID}" --zone="${EU_ZONE}" \
  "${EU_INSTANCE}:~/nanowire/data/*.csv.gz" "${SNAP_DIR}/"
ls -lh "${SNAP_DIR}/"

COPYFILE_DISABLE=1 tar -czf "${TARBALL}" -C "${REPO_DIR}" \
  --exclude=obj_dir \
  --exclude=obj_dir_tracker \
  --exclude=obj_dir_appliance \
  --exclude=obj_dir_parsers \
  --exclude=engine-rs/target \
  --exclude=.git \
  --exclude='sim/*.csv' \
  .

echo "[2/4] Provisioning ephemeral ${MACHINE_TYPE} (${INSTANCE_NAME})..."
gcloud compute instances create "${INSTANCE_NAME}" \
  --project="${PROJECT_ID}" \
  --zone="${ZONE}" \
  --machine-type="${MACHINE_TYPE}" \
  --image-family=ubuntu-2404-lts-amd64 \
  --image-project=ubuntu-os-cloud \
  --boot-disk-type=pd-balanced \
  --boot-disk-size=30GB \
  --quiet

cleanup() {
  rm -f "${TARBALL}"
  echo "Cleaning up GCP instance ${INSTANCE_NAME}..."
  gcloud compute instances delete "${INSTANCE_NAME}" \
    --project="${PROJECT_ID}" --zone="${ZONE}" --quiet || true
}
trap cleanup EXIT

echo "Waiting for SSH..."
for _ in $(seq 1 24); do
  if gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="true" 2>/dev/null; then
    break
  fi
  sleep 5
done

echo "[3/4] Uploading Nanowire + clean live snapshot..."
gcloud compute scp \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  "${TARBALL}" "${INSTANCE_NAME}:~/nanowire-multiday.tar.gz"

echo "[4/4] Building & Running 5-Day Lifecycle E2E + Linux RTL Suite..."
gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
  set -euo pipefail
  mkdir -p ~/nanowire
  tar -xzf ~/nanowire-multiday.tar.gz -C ~/nanowire
  rm -f ~/nanowire-multiday.tar.gz

  for i in 1 2 3; do
    sudo apt-get update -qq -o Acquire::Retries=3 && break
    sleep 8
  done
  sudo apt-get install -y -qq --fix-missing build-essential verilator >/dev/null

  cd ~/nanowire

  echo ''
  echo '=========================================================='
  echo '  1. LINUX x86_64 PARSERS, 1024-SYM APPLIANCE & CO-SIM'
  echo '=========================================================='
  make parsers | tail -n 8
  make appliance | tail -n 11
  make cosim | tail -n 13

  echo ''
  echo '=========================================================='
  echo '  2. 5-DAY PRODUCTION LIFECYCLE E2E (CLEAN EU SNAPSHOT)'
  echo '=========================================================='
  python3 control-plane/sim_multiday_lifecycle.py --data-dir data/eu_clean_snapshot --ticks-per-day 200
"
