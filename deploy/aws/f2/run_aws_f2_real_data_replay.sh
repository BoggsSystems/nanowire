#!/usr/bin/env bash
set -euo pipefail

# Automated, self-cleaning 15M-tick real market-data replay on AWS EC2 f2.6xlarge
# Flashes agfi-0b0f2a502cc809711 onto VU47P, streams data/eu_24h/*.csv.gz via APP_PF_BAR4,
# performs mid-stream Twin-Bank AI hot-swap, downloads markout/OE results, and ALWAYS terminates.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
DATA_DIR="${REPO_DIR}/data/eu_24h"
OUT_DIR="${SCRIPT_DIR}/afi_out/f2_real_data_15m"
mkdir -p "${OUT_DIR}"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"
AGFI_ID="${AWS_F2_AGFI:-agfi-0b0f2a502cc809711}"
TS="$(date +%Y%m%d-%H%M%S)"
KEY_NAME="nanowire-f2-15m-${TS}"
KEY_FILE="/tmp/${KEY_NAME}.pem"
SG_NAME="nanowire-f2-15m-sg-${TS}"

INSTANCE_ID=""
SG_ID=""
KEY_CREATED="false"

cleanup() {
    local exit_code=$?
    echo ""
    echo "[cleanup] Cleaning up AWS compute resources..."
    if [[ -n "${INSTANCE_ID}" ]]; then
        echo "[cleanup] Terminating instance ${INSTANCE_ID}..."
        aws ec2 terminate-instances --region "${REGION}" --instance-ids "${INSTANCE_ID}" >/dev/null 2>&1 || true
        aws ec2 wait instance-terminated --region "${REGION}" --instance-ids "${INSTANCE_ID}" >/dev/null 2>&1 || true
        echo "[cleanup] Instance ${INSTANCE_ID} terminated."
    fi
    if [[ -n "${SG_ID}" ]]; then
        aws ec2 delete-security-group --region "${REGION}" --group-id "${SG_ID}" >/dev/null 2>&1 || true
    fi
    if [[ "${KEY_CREATED}" == "true" ]]; then
        aws ec2 delete-key-pair --region "${REGION}" --key-name "${KEY_NAME}" >/dev/null 2>&1 || true
    fi
    rm -f "${KEY_FILE}"
    echo "[cleanup] Done (exit=${exit_code})."
    exit "${exit_code}"
}
trap cleanup EXIT

echo "=== 1. Creating ephemeral SSH key pair & restricted security group ==="
MY_IP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
aws ec2 create-key-pair --region "${REGION}" --key-name "${KEY_NAME}" --query 'KeyMaterial' --output text > "${KEY_FILE}"
chmod 600 "${KEY_FILE}"
KEY_CREATED="true"

VPC_ID=$(aws ec2 describe-vpcs --region "${REGION}" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG_ID=$(aws ec2 create-security-group --region "${REGION}" --group-name "${SG_NAME}" --description "Ephemeral SSH for Nanowire F2 15M replay" --vpc-id "${VPC_ID}" --query 'GroupId' --output text)
aws ec2 authorize-security-group-ingress --region "${REGION}" --group-id "${SG_ID}" --protocol tcp --port 22 --cidr "${MY_IP}/32" >/dev/null

echo "=== 2. Launching f2.6xlarge with FPGA Developer AMI (${AMI_ID}) ==="
INSTANCE_ID=$(aws ec2 run-instances \
    --region "${REGION}" \
    --image-id "${AMI_ID}" \
    --instance-type "f2.6xlarge" \
    --key-name "${KEY_NAME}" \
    --security-group-ids "${SG_ID}" \
    --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":150,"VolumeType":"gp3"}}]' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-f2-15m-${TS}}]" \
    --query 'Instances[0].InstanceId' \
    --output text)

aws ec2 wait instance-running --region "${REGION}" --instance-ids "${INSTANCE_ID}"
PUBLIC_IP=$(aws ec2 describe-instances --region "${REGION}" --instance-ids "${INSTANCE_ID}" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
echo "Instance ${INSTANCE_ID} running at ${PUBLIC_IP}. Waiting for SSH..."

for i in $(seq 1 40); do
    if ssh -o StrictHostKeyChecking=no -o ConnectTimeout=5 -i "${KEY_FILE}" "rocky@${PUBLIC_IP}" "echo ssh_ready" >/dev/null 2>&1; then
        break
    fi
    sleep 5
done

echo "=== 3. Uploading f2_real_data_replay.c, f2_feeder.rs & 15M-tick eu_24h dataset (87 MB) ==="
ssh -o StrictHostKeyChecking=no -i "${KEY_FILE}" "rocky@${PUBLIC_IP}" "mkdir -p /home/rocky/eu_24h"
scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" \
    "${SCRIPT_DIR}/f2_real_data_replay.c" \
    "${REPO_DIR}/engine-rs/src/bin/f2_feeder.rs" \
    "rocky@${PUBLIC_IP}:/home/rocky/"
scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" "${DATA_DIR}"/*.csv.gz "rocky@${PUBLIC_IP}:/home/rocky/eu_24h/"

echo "=== 4. Flashing ${AGFI_ID} & running 15M-tick real market-data replay on VU47P ==="
ssh -o StrictHostKeyChecking=no -i "${KEY_FILE}" "rocky@${PUBLIC_IP}" bash -s -- "${AGFI_ID}" <<'REMOTE_EOF'
set -euo pipefail
AGFI_ID="$1"

if [[ ! -d /home/rocky/aws-fpga ]]; then
    echo "[remote] Cloning aws/aws-fpga (branch f2)..."
    git clone --depth 1 --branch f2 https://github.com/aws/aws-fpga.git /home/rocky/aws-fpga
fi

cd /home/rocky/aws-fpga
set +eu
source /home/rocky/aws-fpga/sdk_setup.sh
set -eu

echo "[remote] Flashing ${AGFI_ID} onto FPGA Slot 0..."
sudo fpga-clear-local-image -S 0
sudo fpga-load-local-image -S 0 -I "${AGFI_ID}"
sudo fpga-describe-local-image -S 0 -R -H

echo "[remote] Compiling f2_real_data_replay..."
cd /home/rocky
gcc -O3 -Wall -I"${SDK_DIR}/userspace/include" -L"${SDK_DIR}/userspace/lib/so" \
    f2_real_data_replay.c -lfpga_mgmt -Wl,-rpath,"${SDK_DIR}/userspace/lib/so" \
    -o f2_real_data_replay

echo "[remote] Running 15M-tick calibrated real market-data replay..."
sudo LD_LIBRARY_PATH="${SDK_DIR}/userspace/lib/so:${LD_LIBRARY_PATH:-}" ./f2_real_data_replay /home/rocky/eu_24h

echo "[remote] Compiling & running Rust f2_feeder --mode bar4 on physical VU47P..."
if ! command -v rustc >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
    source "$HOME/.cargo/env"
fi
rustc --edition 2021 -O /home/rocky/f2_feeder.rs -o /home/rocky/f2_feeder
sudo /home/rocky/f2_feeder --mode bar4 --ticks 20000 --agfi-id "${AGFI_ID}" --audit-out /tmp/f2_rust_bar4_audit.jsonl
/home/rocky/f2_feeder --mode verify-audit --audit-in /tmp/f2_rust_bar4_audit.jsonl
REMOTE_EOF

echo "=== 5. Downloading calibrated 15M-tick & Rust BAR4 results ==="
scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" \
    "rocky@${PUBLIC_IP}:/tmp/f2_real_data_summary.json" \
    "rocky@${PUBLIC_IP}:/tmp/f2_real_data_oe_frames.csv" \
    "rocky@${PUBLIC_IP}:/tmp/f2_rust_bar4_audit.jsonl" \
    "rocky@${PUBLIC_IP}:/tmp/f2_rust_bar4_audit.jsonl.manifest.json" \
    "${OUT_DIR}/"

echo "=== 15M-Tick Real-Data VU47P Replay Complete! Saved in ${OUT_DIR} ==="
cat "${OUT_DIR}/f2_real_data_summary.json"
