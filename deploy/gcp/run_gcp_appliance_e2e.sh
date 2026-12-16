#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-sc200-vivado-buil}"
EU_ZONE="${GCP_EU_ZONE:-europe-west1-b}"
EU_INSTANCE="${GCP_EU_INSTANCE:-nanowire-eu-recorder}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-e2e-appliance}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-c3-standard-8}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
SNAP_DIR="${REPO_DIR}/data/eu_snapshot"
TARBALL="/tmp/nanowire-e2e.tar.gz"

echo "=========================================================="
echo "  NANOWIRE GCP E2E VIRTUAL 1U APPLIANCE & GATE 0A TEST"
echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
echo "=========================================================="

mkdir -p "${SNAP_DIR}"
echo "[1/4] Fetching live snapshot from ${EU_INSTANCE} (${EU_ZONE})..."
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

echo "[3/4] Uploading Nanowire + live snapshot..."
gcloud compute scp \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  "${TARBALL}" "${INSTANCE_NAME}:~/nanowire-e2e.tar.gz"

echo "[4/4] Running Gate 0A 5-Pair Proof, Virtual 1U Appliance Replay & Xeon Bench..."
gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
  set -euo pipefail
  mkdir -p ~/nanowire
  tar -xzf ~/nanowire-e2e.tar.gz -C ~/nanowire
  rm -f ~/nanowire-e2e.tar.gz

  sudo apt-get update -qq
  sudo apt-get install -y -qq build-essential verilator python3-pip python3-numpy curl >/dev/null || {
    sleep 5
    sudo apt-get update -qq
    sudo apt-get install -y -qq --fix-missing build-essential verilator python3-pip python3-numpy curl >/dev/null
  }
  pip3 install -q --break-system-packages lightgbm scikit-learn
  if ! command -v cargo >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y >/dev/null 2>&1
  fi
  export PATH=\"\$HOME/.cargo/bin:\$PATH\"

  cd ~/nanowire

  echo ''
  echo '=========================================================='
  echo '  PROOF 1: GATE 0A 5-PAIR LIVE MULTI-EXCHANGE SCORECARD'
  echo '=========================================================='
  for PAIR in BTC_USD ETH_USD SOL_USD XRP_USD LINK_USD; do
    if [ -f \"data/eu_snapshot/\${PAIR}.csv.gz\" ]; then
      echo \"--- \${PAIR} ---\"
      python3 quant/train_gbdt.py --input \"data/eu_snapshot/\${PAIR}.csv.gz\" | tail -n 14
      python3 quant/shadow_mm.py --input \"data/eu_snapshot/\${PAIR}.csv.gz\" --sweep | tail -n 14
    fi
  done
  # Ensure BTC_USD model is active in Bank 1 for appliance replay
  python3 quant/train_gbdt.py --input data/eu_snapshot/BTC_USD.csv.gz >/dev/null

  echo ''
  echo '=========================================================='
  echo '  PROOF 2: LINUX x86_64 PARSERS, APPLIANCE & CO-SIM'
  echo '=========================================================='
  make parsers | tail -n 8
  make appliance | tail -n 9
  make cosim | tail -n 10
  make sim | tail -n 11

  echo ''
  echo '=========================================================='
  echo '  PROOF 3: LIVE REAL-DATA VIRTUAL 1U APPLIANCE REPLAY'
  echo '=========================================================='
  python3 control-plane/replay_live_appliance.py --data-dir data/eu_snapshot --max-ticks-per-sym 500

  echo ''
  echo '=========================================================='
  echo '  PROOF 4: BARE-METAL XEON TARGET-A LATENCY BENCHMARK'
  echo '=========================================================='
  lscpu | grep -E 'Model name|CPU\(s\):' || true
  python3 golden/model.py
  (cd engine-rs && cargo build --release)
  taskset -c 2 ./engine-rs/target/release/nanowire-engine --all sim/banks.csv sim/vectors.csv
"
