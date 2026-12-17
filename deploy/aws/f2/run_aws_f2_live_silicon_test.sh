#!/usr/bin/env bash
set -euo pipefail

# Automated, self-cleaning live VU47P silicon test on AWS EC2 f2.6xlarge
# Flashes agfi-0b0f2a502cc809711 (v2 512-bit PCIS DMA + OCL), runs live OCL + XDMA
# hardware verification, downloads real hardware OE frames, and ALWAYS terminates.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/afi_out/f2_live_silicon_results"
mkdir -p "${OUT_DIR}"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"
AGFI_ID="${AWS_F2_AGFI:-agfi-0b0f2a502cc809711}"
TS="$(date +%Y%m%d-%H%M%S)"
KEY_NAME="nanowire-f2-live-${TS}"
KEY_FILE="/tmp/${KEY_NAME}.pem"
SG_NAME="nanowire-f2-live-sg-${TS}"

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
SG_ID=$(aws ec2 create-security-group --region "${REGION}" --group-name "${SG_NAME}" --description "Ephemeral SSH for Nanowire F2 live silicon test" --vpc-id "${VPC_ID}" --query 'GroupId' --output text)
aws ec2 authorize-security-group-ingress --region "${REGION}" --group-id "${SG_ID}" --protocol tcp --port 22 --cidr "${MY_IP}/32" >/dev/null

echo "=== 2. Launching f2.6xlarge with FPGA Developer AMI (${AMI_ID}) ==="
INSTANCE_ID=$(aws ec2 run-instances \
    --region "${REGION}" \
    --image-id "${AMI_ID}" \
    --instance-type "f2.6xlarge" \
    --key-name "${KEY_NAME}" \
    --security-group-ids "${SG_ID}" \
    --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":150,"VolumeType":"gp3"}}]' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-f2-live-${TS}}]" \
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

echo "=== 3. Uploading f2_live_silicon_test.c ==="
scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" "${SCRIPT_DIR}/f2_live_silicon_test.c" "rocky@${PUBLIC_IP}:/home/rocky/f2_live_silicon_test.c"

echo "=== 4. Flashing ${AGFI_ID} onto VU47P & running live OCL + 512-bit PCIS DMA test ==="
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

echo "[remote] Clearing & flashing ${AGFI_ID} onto FPGA Slot 0..."
sudo fpga-clear-local-image -S 0
sudo fpga-load-local-image -S 0 -I "${AGFI_ID}"
sudo fpga-describe-local-image -S 0 -R -H

echo "[remote] Compiling f2_live_silicon_test..."
cd /home/rocky
gcc -O2 -Wall -I"${SDK_DIR}/userspace/include" -L"${SDK_DIR}/userspace/lib/so" \
    f2_live_silicon_test.c -lfpga_mgmt -Wl,-rpath,"${SDK_DIR}/userspace/lib/so" \
    -o f2_live_silicon_test

echo "[remote] Running live VU47P hardware test..."
sudo LD_LIBRARY_PATH="${SDK_DIR}/userspace/lib/so:${LD_LIBRARY_PATH:-}" ./f2_live_silicon_test
REMOTE_EOF

echo "=== 5. Downloading hardware OE frames & summary ==="
scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" \
    "rocky@${PUBLIC_IP}:/tmp/f2_hw_oe_frames.csv" \
    "rocky@${PUBLIC_IP}:/tmp/f2_live_silicon_summary.txt" \
    "${OUT_DIR}/"

echo "=== Live VU47P Silicon Test Complete! Saved in ${OUT_DIR} ==="
cat "${OUT_DIR}/f2_live_silicon_summary.txt"
