#!/usr/bin/env bash
set -euo pipefail

# Automated, self-cleaning live Deribit Testnet -> AWS F2 VU47P loopback test
# Uses v3 AGFI (agfi-08b5485a1f1f1b559) if available, otherwise v2 (agfi-0b0f2a502cc809711).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
OUT_DIR="${SCRIPT_DIR}/afi_out/deribit_testnet"
mkdir -p "${OUT_DIR}"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"

V3_STATE="$(aws ec2 describe-fpga-images --region "${REGION}" --fpga-image-ids afi-04bbb1c04f0de8859 --query 'FpgaImages[0].State.Code' --output text 2>/dev/null || echo "pending")"
if [[ "${V3_STATE}" == "available" ]]; then
    AGFI_ID="agfi-08b5485a1f1f1b559"
else
    AGFI_ID="${AWS_F2_AGFI:-agfi-0b0f2a502cc809711}"
fi
echo "=== Using AGFI: ${AGFI_ID} (v3 state: ${V3_STATE}) ==="

TS="$(date +%Y%m%d-%H%M%S)"
KEY_NAME="nanowire-f2-deribit-${TS}"
KEY_FILE="/tmp/${KEY_NAME}.pem"
SG_NAME="nanowire-f2-deribit-sg-${TS}"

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

MY_IP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
aws ec2 create-key-pair --region "${REGION}" --key-name "${KEY_NAME}" --query 'KeyMaterial' --output text > "${KEY_FILE}"
chmod 600 "${KEY_FILE}"
KEY_CREATED="true"

VPC_ID=$(aws ec2 describe-vpcs --region "${REGION}" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG_ID=$(aws ec2 create-security-group --region "${REGION}" --group-name "${SG_NAME}" --description "Ephemeral SSH for Nanowire F2 Deribit loopback" --vpc-id "${VPC_ID}" --query 'GroupId' --output text)
aws ec2 authorize-security-group-ingress --region "${REGION}" --group-id "${SG_ID}" --protocol tcp --port 22 --cidr "${MY_IP}/32" >/dev/null

INSTANCE_ID=$(aws ec2 run-instances \
    --region "${REGION}" \
    --image-id "${AMI_ID}" \
    --instance-type "f2.6xlarge" \
    --key-name "${KEY_NAME}" \
    --security-group-ids "${SG_ID}" \
    --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":150,"VolumeType":"gp3"}}]' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-f2-deribit-${TS}}]" \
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

scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" \
    "${REPO_DIR}/tools/deribit_testnet_loopback.py" \
    "rocky@${PUBLIC_IP}:/home/rocky/deribit_testnet_loopback.py"

ssh -o StrictHostKeyChecking=no -i "${KEY_FILE}" "rocky@${PUBLIC_IP}" bash -s -- "${AGFI_ID}" <<'REMOTE_EOF'
set -euo pipefail
AGFI_ID="$1"
if [[ ! -d /home/rocky/aws-fpga ]]; then
    git clone --depth 1 --branch f2 https://github.com/aws/aws-fpga.git /home/rocky/aws-fpga
fi
cd /home/rocky/aws-fpga
set +eu
source /home/rocky/aws-fpga/sdk_setup.sh
set -eu
sudo fpga-clear-local-image -S 0
sudo fpga-load-local-image -S 0 -I "${AGFI_ID}"
sudo fpga-describe-local-image -S 0 -R -H
sudo python3 /home/rocky/deribit_testnet_loopback.py
REMOTE_EOF

scp -o StrictHostKeyChecking=no -i "${KEY_FILE}" \
    "rocky@${PUBLIC_IP}:/tmp/deribit_testnet_loopback.json" \
    "${OUT_DIR}/deribit_testnet_loopback.json"

cat "${OUT_DIR}/deribit_testnet_loopback.json"
