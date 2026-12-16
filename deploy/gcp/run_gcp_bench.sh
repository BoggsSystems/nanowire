#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-sc200-vivado-buil}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-c3-bench}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-c3-standard-8}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TARBALL="/tmp/nanowire-src.tar.gz"

echo "=========================================================="
echo "  NANOWIRE GCP BENCHMARK RUNNER"
echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
echo "=========================================================="

tar -czf "${TARBALL}" -C "${REPO_DIR}" \
  --exclude=obj_dir \
  --exclude=engine-rs/target \
  --exclude=.git \
  --exclude='sim/*.csv' \
  .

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

gcloud compute scp \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  "${TARBALL}" "${INSTANCE_NAME}:~/nanowire-src.tar.gz"

gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
  set -euo pipefail
  mkdir -p ~/nanowire
  tar -xzf ~/nanowire-src.tar.gz -C ~/nanowire
  rm -f ~/nanowire-src.tar.gz
  sudo apt-get update -qq
  sudo apt-get install -y -qq build-essential verilator python3-pip python3-numpy curl >/dev/null
  pip3 install -q --break-system-packages lightgbm scikit-learn websockets
  if ! command -v cargo >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y >/dev/null 2>&1
  fi
  export PATH=\"\$HOME/.cargo/bin:\$PATH\"
  cd ~/nanowire
  echo '--- GCP CPU INFO ---'
  lscpu | grep -E 'Model name|CPU\(s\):|Flags' | head -n 3 || true
  taskset -c 2 make all
"
