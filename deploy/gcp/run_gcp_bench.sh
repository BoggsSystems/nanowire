#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-c4-bench}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-c4-standard-8}"

echo "=========================================================="
echo "  NANOWIRE GCP BENCHMARK RUNNER"
echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
echo "=========================================================="

gcloud compute instances create "${INSTANCE_NAME}" \
  --project="${PROJECT_ID}" \
  --zone="${ZONE}" \
  --machine-type="${MACHINE_TYPE}" \
  --image-family=ubuntu-2404-lts-amd64 \
  --image-project=ubuntu-os-cloud \
  --boot-disk-size=30GB \
  --quiet

cleanup() {
  echo "Cleaning up GCP instance ${INSTANCE_NAME}..."
  gcloud compute instances delete "${INSTANCE_NAME}" \
    --project="${PROJECT_ID}" --zone="${ZONE}" --quiet || true
}
trap cleanup EXIT

echo "Waiting for SSH..."
for _ in $(seq 1 20); do
  if gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="true" 2>/dev/null; then
    break
  fi
  sleep 5
done

gcloud compute scp --recurse \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  "$(cd "$(dirname "$0")/../.." && pwd)" \
  "${INSTANCE_NAME}:~/nanowire"

gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
  set -e
  sudo apt-get update -qq
  sudo apt-get install -y -qq build-essential verilator python3-pip python3-numpy curl >/dev/null
  pip3 install -q --break-system-packages lightgbm websockets
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y >/dev/null 2>&1
  export PATH=\"\$HOME/.cargo/bin:\$PATH\"
  cd ~/nanowire
  taskset -c 2 make all
"
