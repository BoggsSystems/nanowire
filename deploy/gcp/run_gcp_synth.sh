#!/usr/bin/env bash
set -euo pipefail

PROJECT_ID="${GCP_PROJECT_ID:-sc200-vivado-buil}"
ZONE="${GCP_ZONE:-us-central1-a}"
INSTANCE_NAME="${GCP_INSTANCE_NAME:-nanowire-synth-vm}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-e2-standard-4}"
REPO_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
TARBALL="/tmp/nanowire-synth-src.tar.gz"

echo "=========================================================="
echo "  NANOWIRE GCP ULTRASCALE+ (xcup) SYNTHESIS RUNNER"
echo "  Project: ${PROJECT_ID} | Zone: ${ZONE} | Type: ${MACHINE_TYPE}"
echo "=========================================================="

tar -czf "${TARBALL}" -C "${REPO_DIR}" rtl

gcloud compute instances create "${INSTANCE_NAME}" \
  --project="${PROJECT_ID}" \
  --zone="${ZONE}" \
  --machine-type="${MACHINE_TYPE}" \
  --image-family=ubuntu-2404-lts-amd64 \
  --image-project=ubuntu-os-cloud \
  --boot-disk-type=pd-balanced \
  --boot-disk-size=20GB \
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
  "${TARBALL}" "${INSTANCE_NAME}:~/nanowire-synth-src.tar.gz"

gcloud compute ssh "${INSTANCE_NAME}" --project="${PROJECT_ID}" --zone="${ZONE}" --command="
  set -euo pipefail
  mkdir -p ~/nanowire-synth
  tar -xzf ~/nanowire-synth-src.tar.gz -C ~/nanowire-synth
  rm -f ~/nanowire-synth-src.tar.gz

  sudo apt-get update -qq
  sudo apt-get install -y -qq yosys curl unzip >/dev/null

  curl -sSL -o /tmp/sv2v-Linux.zip https://github.com/zachjs/sv2v/releases/latest/download/sv2v-Linux.zip
  unzip -qo /tmp/sv2v-Linux.zip -d /tmp/sv2v_bin
  SV2V_BIN=\$(find /tmp/sv2v_bin -name sv2v -type f | head -n 1)
  chmod +x \"\${SV2V_BIN}\"

  cd ~/nanowire-synth

  echo ''
  echo '=========================================================='
  echo '  SYNTHESIS 1/2: nanowire_top (1-Lane Core, Xilinx xcup)'
  echo '=========================================================='
  \"\${SV2V_BIN}\" -DSYNTHESIS \
    rtl/nanowire_pkg.sv rtl/lob_top.sv rtl/feature_engine.sv \
    rtl/gbdt_inference.sv rtl/risk_gate.sv rtl/nanowire_top.sv > synth_core.v
  yosys -q -l synth_core.log -p 'read_verilog synth_core.v; synth_xilinx -family xcup -top nanowire_top; stat; ltp'
  grep -A 45 'Printing statistics' synth_core.log | tail -n 35
  grep -A 6 'Longest topological path' synth_core.log || true

  echo ''
  echo '=========================================================='
  echo '  SYNTHESIS 2/2: nanowire_appliance_top (8-Symbol 1U, xcup)'
  echo '=========================================================='
  \"\${SV2V_BIN}\" -DSYNTHESIS \
    rtl/nanowire_pkg.sv rtl/lob_top.sv rtl/feature_engine.sv \
    rtl/gbdt_inference.sv rtl/risk_gate.sv rtl/order_tracker.sv \
    rtl/axi_lite_csr.sv rtl/wire_parser.sv rtl/cancel_emitter.sv \
    rtl/nanowire_appliance_top.sv > synth_appliance.v
  yosys -q -l synth_appliance.log -p 'read_verilog synth_appliance.v; synth_xilinx -family xcup -top nanowire_appliance_top; stat; ltp'
  grep -A 45 'Printing statistics' synth_appliance.log | tail -n 35
  grep -A 6 'Longest topological path' synth_appliance.log || true
"
