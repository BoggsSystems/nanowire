#!/usr/bin/env bash
set -euo pipefail

# Self-cleaning AWS EC2 AMD Vivado build & timing closure runner for Nanowire
# Targets AWS F2 Virtex UltraScale+ VU47P (xcvu47p-fsvh2892-2-e) @ 322.265 MHz

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
REPORTS_LOCAL_DIR="${SCRIPT_DIR}/reports"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"
TS="$(date +%Y%m%d-%H%M%S)"
KEY_NAME="nanowire-vivado-${TS}"
KEY_FILE="/tmp/${KEY_NAME}.pem"
SG_NAME="nanowire-vivado-sg-${TS}"

INSTANCE_ID=""
SG_ID=""
KEY_CREATED="false"

cleanup() {
    local exit_code=$?
    echo ""
    echo "[cleanup] Cleaning up AWS resources..."
    if [[ -n "${INSTANCE_ID}" ]]; then
        echo "[cleanup] Terminating instance ${INSTANCE_ID}..."
        aws ec2 terminate-instances --region "${REGION}" --instance-ids "${INSTANCE_ID}" >/dev/null 2>&1 || true
        aws ec2 wait instance-terminated --region "${REGION}" --instance-ids "${INSTANCE_ID}" >/dev/null 2>&1 || true
        echo "[cleanup] Instance ${INSTANCE_ID} terminated."
    fi
    if [[ -n "${SG_ID}" ]]; then
        echo "[cleanup] Deleting security group ${SG_ID}..."
        aws ec2 delete-security-group --region "${REGION}" --group-id "${SG_ID}" >/dev/null 2>&1 || true
    fi
    if [[ "${KEY_CREATED}" == "true" ]]; then
        echo "[cleanup] Deleting key pair ${KEY_NAME}..."
        aws ec2 delete-key-pair --region "${REGION}" --key-name "${KEY_NAME}" >/dev/null 2>&1 || true
    fi
    rm -f "${KEY_FILE}"
    echo "[cleanup] Done (exit=${exit_code})."
    exit "${exit_code}"
}
trap cleanup EXIT

echo "=== 1. Checking Standard vCPU quota in ${REGION} ==="
STD_QUOTA=$(aws service-quotas get-service-quota \
    --region "${REGION}" \
    --service-code ec2 \
    --quota-code L-1216C47A \
    --query 'Quota.Value' \
    --output text 2>/dev/null || echo "5")
STD_QUOTA_INT="${STD_QUOTA%%.*}"
if [[ "${STD_QUOTA_INT}" -ge 8 ]]; then
    INSTANCE_TYPE="r5.2xlarge"
else
    INSTANCE_TYPE="r5.xlarge"
fi
echo "Standard vCPU quota: ${STD_QUOTA} -> using ${INSTANCE_TYPE}"

echo "=== 2. Creating ephemeral SSH key pair & restricted security group ==="
MY_IP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
if [[ -z "${MY_IP}" ]]; then
    echo "ERROR: Could not determine public IP via checkip.amazonaws.com" >&2
    exit 1
fi

aws ec2 create-key-pair \
    --region "${REGION}" \
    --key-name "${KEY_NAME}" \
    --query 'KeyMaterial' \
    --output text > "${KEY_FILE}"
chmod 600 "${KEY_FILE}"
KEY_CREATED="true"

VPC_ID=$(aws ec2 describe-vpcs \
    --region "${REGION}" \
    --filters Name=isDefault,Values=true \
    --query 'Vpcs[0].VpcId' \
    --output text)

SG_ID=$(aws ec2 create-security-group \
    --region "${REGION}" \
    --group-name "${SG_NAME}" \
    --description "Ephemeral SSH for Nanowire Vivado build" \
    --vpc-id "${VPC_ID}" \
    --query 'GroupId' \
    --output text)

aws ec2 authorize-security-group-ingress \
    --region "${REGION}" \
    --group-id "${SG_ID}" \
    --protocol tcp \
    --port 22 \
    --cidr "${MY_IP}/32" >/dev/null

echo "=== 3. Launching ${INSTANCE_TYPE} with FPGA Developer AMI (${AMI_ID}) ==="
RUN_OUT=""
for attempt in 1 2; do
    if RUN_OUT=$(aws ec2 run-instances \
        --region "${REGION}" \
        --image-id "${AMI_ID}" \
        --instance-type "${INSTANCE_TYPE}" \
        --key-name "${KEY_NAME}" \
        --security-group-ids "${SG_ID}" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-vivado-${TS}}]" \
        --query 'Instances[0].InstanceId' \
        --output text 2>&1); then
        INSTANCE_ID="${RUN_OUT}"
        break
    else
        echo "Launch attempt ${attempt} failed: ${RUN_OUT}"
        if [[ "${RUN_OUT}" == *"OptInRequired"* && "${attempt}" -eq 1 ]]; then
            echo "Waiting 30s for AWS Marketplace subscription propagation..."
            sleep 30
        else
            exit 1
        fi
    fi
done

echo "Launched instance ${INSTANCE_ID}. Waiting for running state..."
aws ec2 wait instance-running --region "${REGION}" --instance-ids "${INSTANCE_ID}"

PUBLIC_IP=$(aws ec2 describe-instances \
    --region "${REGION}" \
    --instance-ids "${INSTANCE_ID}" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' \
    --output text)
echo "Instance ${INSTANCE_ID} running at ${PUBLIC_IP}. Waiting for SSH..."

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i "${KEY_FILE}")
SSH_USER=""
for i in $(seq 1 36); do
    for u in rocky centos ec2-user; do
        if ssh "${SSH_OPTS[@]}" "${u}@${PUBLIC_IP}" "echo ok" >/dev/null 2>&1; then
            SSH_USER="${u}"
            break 2
        fi
    done
    sleep 5
done

if [[ -z "${SSH_USER}" ]]; then
    echo "ERROR: Timed out waiting for SSH on ${PUBLIC_IP}" >&2
    exit 1
fi
echo "SSH connected as ${SSH_USER}@${PUBLIC_IP}."

echo "=== 4. Uploading RTL and Vivado TCL script ==="
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}" "mkdir -p ~/nanowire_vivado/rtl ~/nanowire_vivado/reports"
scp "${SSH_OPTS[@]}" "${REPO_DIR}/rtl/"*.sv "${SSH_USER}@${PUBLIC_IP}:~/nanowire_vivado/rtl/"
scp "${SSH_OPTS[@]}" "${SCRIPT_DIR}/build_vivado.tcl" "${SSH_USER}@${PUBLIC_IP}:~/nanowire_vivado/"

echo "=== 5. Running xvlog syntax check + Vivado synth/place/route on VU47P ==="
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}" bash -s <<'REMOTE_EOF'
set -euo pipefail
cd ~/nanowire_vivado

SETTINGS_SH=$(find /opt/Xilinx /tools/Xilinx /opt -maxdepth 4 -name "settings64.sh" 2>/dev/null | grep -i vivado | head -n 1 || true)
if [[ -z "${SETTINGS_SH}" ]]; then
    SETTINGS_SH=$(find /opt /tools -maxdepth 4 -name "settings64.sh" 2>/dev/null | head -n 1 || true)
fi
if [[ -z "${SETTINGS_SH}" ]]; then
    echo "ERROR: Could not locate Vivado settings64.sh under /opt or /tools" >&2
    ls -la /opt || true
    exit 1
fi

echo "Sourcing ${SETTINGS_SH}"
set +u
source "${SETTINGS_SH}"
set -u

vivado -version

echo "--- Running xvlog -sv elaboration/syntax check (appliance + parsers) ---"
xvlog -sv \
    rtl/nanowire_pkg.sv \
    rtl/gbdt_inference.sv \
    rtl/risk_gate.sv \
    rtl/symbol_lut.sv \
    rtl/axi_lite_csr.sv \
    rtl/wire_parser.sv \
    rtl/cancel_emitter.sv \
    rtl/nanowire_bram_core.sv \
    rtl/nanowire_appliance_top.sv \
    rtl/parser_sbe.sv \
    rtl/parser_ouch50.sv

echo "--- Running Vivado batch build (synth -> opt -> place -> phys_opt -> route) ---"
vivado -mode batch -nojournal -log vivado.log -source build_vivado.tcl
REMOTE_EOF

echo "=== 6. Downloading Vivado reports ==="
mkdir -p "${REPORTS_LOCAL_DIR}"
scp "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}:~/nanowire_vivado/reports/*" "${REPORTS_LOCAL_DIR}/"
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}" "tail -n 60 ~/nanowire_vivado/vivado.log" > "${REPORTS_LOCAL_DIR}/vivado_tail.log"

echo "Reports saved to ${REPORTS_LOCAL_DIR}:"
ls -lh "${REPORTS_LOCAL_DIR}"
