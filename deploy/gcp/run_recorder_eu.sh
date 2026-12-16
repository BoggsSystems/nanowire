#!/usr/bin/env bash
set -euo pipefail

CMD="${1:-status}"
PROJECT_ID="${GCP_PROJECT_ID:-sc200-vivado-buil}"
ZONE="${GCP_ZONE:-europe-west1-b}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-eu-recorder}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-e2-small}"
DURATION="${RECORDER_DURATION:-86400}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TARBALL="/tmp/nanowire-recorder.tar.gz"

case "${CMD}" in
  start)
    echo "=========================================================="
    echo "  NANOWIRE EU 24H RECORDER — DEPLOYING"
    echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
    echo "=========================================================="

    tar -czf "${TARBALL}" -C "${REPO_DIR}" \
      --exclude=obj_dir --exclude=obj_dir_tracker --exclude=engine-rs/target \
      --exclude=.git --exclude=data --exclude='sim/*.csv' .

    gcloud compute instances create "${INSTANCE_NAME}" \
      --project="${PROJECT_ID}" \
      --zone="${ZONE}" \
      --machine-type="${MACHINE_TYPE}" \
      --image-family=ubuntu-2404-lts-amd64 \
      --image-project=ubuntu-os-cloud \
      --boot-disk-size=20GB \
      --quiet

    echo "Waiting for SSH..."
    for _ in $(seq 1 24); do
      if gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="true" 2>/dev/null; then
        break
      fi
      sleep 5
    done

    gcloud compute scp \
      --project="${PROJECT_ID}" --zone="${ZONE}" \
      "${TARBALL}" "${INSTANCE_NAME}:~/nanowire-recorder.tar.gz"
    rm -f "${TARBALL}"

    gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
      set -euo pipefail
      mkdir -p ~/nanowire/data
      tar -xzf ~/nanowire-recorder.tar.gz -C ~/nanowire
      rm -f ~/nanowire-recorder.tar.gz
      sudo apt-get update -qq
      sudo apt-get install -y -qq python3-pip >/dev/null
      pip3 install -q --break-system-packages websockets certifi
      cd ~/nanowire
      nohup python3 quant/record_multi.py --duration ${DURATION} --max-ticks 15000000 --out-dir ~/nanowire/data > ~/recorder.log 2>&1 < /dev/null &
      sleep 20
      echo '--- PROCESS ---'
      pgrep -af record_multi.py || true
      echo '--- RECORDER LOG ---'
      cat ~/recorder.log || true
      echo '--- DATA FILES ---'
      ls -lh ~/nanowire/data/ || true
    "
    ;;

  status)
    gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
      pgrep -af record_multi.py || echo 'NOT RUNNING'
      echo '--- LAST LOG LINES ---'
      tail -n 10 ~/recorder.log || true
      echo '--- DATA FILES ---'
      ls -lh ~/nanowire/data/ || true
    "
    ;;

  fetch)
    mkdir -p "${REPO_DIR}/data/eu_24h"
    gcloud compute scp --recurse \
      --project="${PROJECT_ID}" --zone="${ZONE}" \
      "${INSTANCE_NAME}:~/nanowire/data/*" "${REPO_DIR}/data/eu_24h/"
    echo "Fetched EU data -> ${REPO_DIR}/data/eu_24h/"
    ls -lh "${REPO_DIR}/data/eu_24h/"
    ;;

  stop)
    echo "Deleting ${INSTANCE_NAME} in ${ZONE}..."
    gcloud compute instances delete "${INSTANCE_NAME}" \
      --project="${PROJECT_ID}" --zone="${ZONE}" --quiet
    ;;

  *)
    echo "Usage: $0 {start|status|fetch|stop}"
    exit 1
    ;;
esac
