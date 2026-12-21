#!/usr/bin/env bash
set -euo pipefail

# Automated, self-cleaning AWS EC2 F2 Amazon FPGA Image (AFI) builder for Nanowire
# Runs on a standard CPU VM (r5.4xlarge / r5.2xlarge) using the free AWS FPGA Developer AMI
# and registers an official VU47P AFI/AGFI via S3 + `aws ec2 create-fpga-image`.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
OUT_DIR="${SCRIPT_DIR}/afi_out"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"
ACCOUNT_ID="$(aws sts get-caller-identity --query 'Account' --output text)"
S3_BUCKET="${AWS_F2_S3_BUCKET:-nanowire-f2-afi-${ACCOUNT_ID}}"
TS="$(date +%Y%m%d-%H%M%S)"
KEY_NAME="nanowire-f2-afi-${TS}"
KEY_FILE="/tmp/${KEY_NAME}.pem"
SG_NAME="nanowire-f2-afi-sg-${TS}"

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

echo "=== 1. Ensuring S3 bucket s3://${S3_BUCKET} exists in ${REGION} ==="
if ! aws s3api head-bucket --bucket "${S3_BUCKET}" --region "${REGION}" >/dev/null 2>&1; then
    aws s3api create-bucket --bucket "${S3_BUCKET}" --region "${REGION}" >/dev/null
fi
aws s3api put-object --bucket "${S3_BUCKET}" --key "dcp/" >/dev/null
aws s3api put-object --bucket "${S3_BUCKET}" --key "logs/" >/dev/null

echo "=== 2. Selecting build instance from Standard vCPU quota ==="
STD_QUOTA=$(aws service-quotas get-service-quota \
    --region "${REGION}" --service-code ec2 --quota-code L-1216C47A \
    --query 'Quota.Value' --output text 2>/dev/null || echo "16")
STD_QUOTA_INT="${STD_QUOTA%%.*}"
if [[ "${STD_QUOTA_INT}" -ge 16 ]]; then
    INSTANCE_TYPE="r5.4xlarge"
else
    INSTANCE_TYPE="r5.2xlarge"
fi
echo "Standard vCPU quota: ${STD_QUOTA} -> using ${INSTANCE_TYPE} (150 GB gp3)"

echo "=== 3. Creating ephemeral SSH key pair & restricted security group ==="
MY_IP="$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')"
aws ec2 create-key-pair --region "${REGION}" --key-name "${KEY_NAME}" --query 'KeyMaterial' --output text > "${KEY_FILE}"
chmod 600 "${KEY_FILE}"
KEY_CREATED="true"

VPC_ID=$(aws ec2 describe-vpcs --region "${REGION}" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG_ID=$(aws ec2 create-security-group --region "${REGION}" --group-name "${SG_NAME}" --description "Ephemeral SSH for Nanowire F2 AFI build" --vpc-id "${VPC_ID}" --query 'GroupId' --output text)
aws ec2 authorize-security-group-ingress --region "${REGION}" --group-id "${SG_ID}" --protocol tcp --port 22 --cidr "${MY_IP}/32" >/dev/null

echo "=== 4. Launching ${INSTANCE_TYPE} with FPGA Developer AMI (${AMI_ID}) ==="
INSTANCE_ID=$(aws ec2 run-instances \
    --region "${REGION}" \
    --image-id "${AMI_ID}" \
    --instance-type "${INSTANCE_TYPE}" \
    --key-name "${KEY_NAME}" \
    --security-group-ids "${SG_ID}" \
    --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":150,"VolumeType":"gp3"}}]' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-f2-afi-${TS}}]" \
    --query 'Instances[0].InstanceId' \
    --output text)

aws ec2 wait instance-running --region "${REGION}" --instance-ids "${INSTANCE_ID}"
PUBLIC_IP=$(aws ec2 describe-instances --region "${REGION}" --instance-ids "${INSTANCE_ID}" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
echo "Instance ${INSTANCE_ID} running at ${PUBLIC_IP}. Waiting for SSH..."

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i "${KEY_FILE}")
SSH_USER=""
for _ in $(seq 1 40); do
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

echo "=== 5. Uploading Nanowire RTL & F2 OCL Shim ==="
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}" "mkdir -p ~/nanowire_rtl"
scp "${SSH_OPTS[@]}" \
    "${REPO_DIR}/rtl/nanowire_pkg.sv" \
    "${REPO_DIR}/rtl/gbdt_inference_v2.sv" \
    "${REPO_DIR}/rtl/symbol_lut.sv" \
    "${REPO_DIR}/rtl/axi_lite_csr.sv" \
    "${REPO_DIR}/rtl/wire_parser.sv" \
    "${REPO_DIR}/rtl/cancel_emitter.sv" \
    "${REPO_DIR}/rtl/sentinel_risk_gate.sv" \
    "${REPO_DIR}/rtl/quoter_options_engine.sv" \
    "${REPO_DIR}/rtl/hedger_delta_engine.sv" \
    "${REPO_DIR}/rtl/nanowire_bram_core.sv" \
    "${REPO_DIR}/rtl/nanowire_appliance_top.sv" \
    "${SCRIPT_DIR}/cl_nanowire_ocl_shim.sv" \
    "${SCRIPT_DIR}/cl_nanowire_pcis_dma.sv" \
    "${SSH_USER}@${PUBLIC_IP}:~/nanowire_rtl/"

echo "=== 6. Building AWS F2 DCP (cl_nanowire @ 125 MHz A0 recipe) ==="
ssh "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}" bash -s <<'REMOTE_EOF'
set -eo pipefail
trap 'echo "REMOTE_FAILED at line $LINENO (exit=$?)" >&2' ERR
SETTINGS_SH=$(find /opt/Xilinx /opt -maxdepth 4 -name "settings64.sh" 2>/dev/null | grep -i vivado | head -n 1 || true)
test -n "${SETTINGS_SH}"
echo "[remote] Sourcing ${SETTINGS_SH}"
set +eu
source "${SETTINGS_SH}"
set -e

cd ~
if [[ ! -d aws-fpga ]]; then
    echo "[remote] Cloning aws/aws-fpga (branch f2)..."
    git clone --depth 1 -b f2 https://github.com/aws/aws-fpga.git
fi
cd ~/aws-fpga
echo "[remote] Sourcing hdk_setup.sh..."
set +eu
source hdk_setup.sh
HDK_RC=$?
set -eu
echo "[remote] hdk_setup.sh rc=${HDK_RC} HDK_DIR=${HDK_DIR:-unset}"
test -n "${HDK_DIR:-}"

rm -rf "$HDK_DIR/cl/examples/cl_nanowire"
python3 "$HDK_DIR/cl/examples/create_new_cl.py" --new_cl_name cl_nanowire

export CL_DIR="$HDK_DIR/cl/examples/cl_nanowire"
cp ~/nanowire_rtl/*.sv "$CL_DIR/design/"

# Wire cl_nanowire_ocl_shim into cl_nanowire.sv OCL port block
python3 - <<'PY'
from pathlib import Path
import os
import re

cl_dir = Path(os.environ["CL_DIR"])
cl_sv = cl_dir / "design/cl_nanowire.sv"
txt = cl_sv.read_text()

# Replace default PCIS & OCL tie-off blocks with 512-bit PCIS DMA + OCL Shim
pcis_pattern = re.compile(r"//={10,}\n// PCIS\n//={10,}.*?(?=//={10,}\n// OCL)", re.S)
pcis_inst = """//=============================================================================
// PCIS -> 512-bit AXI4 PCIe DMA Ring Bridge
//=============================================================================
  logic [63:0] nw_dma_rx_tdata, nw_oe_tdata;
  logic        nw_dma_rx_tvalid, nw_dma_rx_tready, nw_dma_rx_tlast;
  logic        nw_oe_tvalid, nw_oe_tlast;

  cl_nanowire_pcis_dma u_cl_nanowire_pcis_dma (
    .clk_main_a0            (clk_main_a0),
    .rst_main_n             (rst_main_n),
    .sh_cl_dma_pcis_awid    (sh_cl_dma_pcis_awid),
    .sh_cl_dma_pcis_awaddr  (sh_cl_dma_pcis_awaddr),
    .sh_cl_dma_pcis_awlen   (sh_cl_dma_pcis_awlen),
    .sh_cl_dma_pcis_awsize  (sh_cl_dma_pcis_awsize),
    .sh_cl_dma_pcis_awburst (sh_cl_dma_pcis_awburst),
    .sh_cl_dma_pcis_awvalid (sh_cl_dma_pcis_awvalid),
    .cl_sh_dma_pcis_awready (cl_sh_dma_pcis_awready),
    .sh_cl_dma_pcis_wdata   (sh_cl_dma_pcis_wdata),
    .sh_cl_dma_pcis_wstrb   (sh_cl_dma_pcis_wstrb),
    .sh_cl_dma_pcis_wlast   (sh_cl_dma_pcis_wlast),
    .sh_cl_dma_pcis_wvalid  (sh_cl_dma_pcis_wvalid),
    .cl_sh_dma_pcis_wready  (cl_sh_dma_pcis_wready),
    .cl_sh_dma_pcis_bid     (cl_sh_dma_pcis_bid),
    .cl_sh_dma_pcis_bresp   (cl_sh_dma_pcis_bresp),
    .cl_sh_dma_pcis_bvalid  (cl_sh_dma_pcis_bvalid),
    .sh_cl_dma_pcis_bready  (sh_cl_dma_pcis_bready),
    .sh_cl_dma_pcis_arid    (sh_cl_dma_pcis_arid),
    .sh_cl_dma_pcis_araddr  (sh_cl_dma_pcis_araddr),
    .sh_cl_dma_pcis_arlen   (sh_cl_dma_pcis_arlen),
    .sh_cl_dma_pcis_arsize  (sh_cl_dma_pcis_arsize),
    .sh_cl_dma_pcis_arburst (sh_cl_dma_pcis_arburst),
    .sh_cl_dma_pcis_arvalid (sh_cl_dma_pcis_arvalid),
    .cl_sh_dma_pcis_arready (cl_sh_dma_pcis_arready),
    .cl_sh_dma_pcis_rid     (cl_sh_dma_pcis_rid),
    .cl_sh_dma_pcis_rdata   (cl_sh_dma_pcis_rdata),
    .cl_sh_dma_pcis_rresp   (cl_sh_dma_pcis_rresp),
    .cl_sh_dma_pcis_rlast   (cl_sh_dma_pcis_rlast),
    .cl_sh_dma_pcis_rvalid  (cl_sh_dma_pcis_rvalid),
    .sh_cl_dma_pcis_rready  (sh_cl_dma_pcis_rready),
    .m_axis_dma_rx_tdata    (nw_dma_rx_tdata),
    .m_axis_dma_rx_tvalid   (nw_dma_rx_tvalid),
    .m_axis_dma_rx_tready   (nw_dma_rx_tready),
    .m_axis_dma_rx_tlast    (nw_dma_rx_tlast),
    .s_axis_oe_tdata        (nw_oe_tdata),
    .s_axis_oe_tvalid       (nw_oe_tvalid),
    .s_axis_oe_tlast        (nw_oe_tlast)
  );

"""
txt, np = pcis_pattern.subn(pcis_inst, txt, count=1)
assert np == 1, "Failed to patch PCIS block in cl_nanowire.sv"

# Replace default OCL tie-off block with Nanowire OCL Shim instantiation
pattern = re.compile(r"//={10,}\n// OCL\n//={10,}.*?(?=//={10,}\n// SDA)", re.S)
shim_inst = """//=============================================================================
// OCL -> Nanowire 1,024-Symbol Appliance Shim
//=============================================================================
  logic nw_tx_laser_en, nw_bypass_relay_en, nw_active_bank_out;
  logic [1:0] nw_effective_op_mode;

  cl_nanowire_ocl_shim u_cl_nanowire_ocl_shim (
    .clk_main_a0           (clk_main_a0),
    .rst_main_n            (rst_main_n),
    .s_axi_awaddr          (ocl_cl_awaddr),
    .s_axi_awvalid         (ocl_cl_awvalid),
    .s_axi_awready         (cl_ocl_awready),
    .s_axi_wdata           (ocl_cl_wdata),
    .s_axi_wstrb           (ocl_cl_wstrb),
    .s_axi_wvalid          (ocl_cl_wvalid),
    .s_axi_wready          (cl_ocl_wready),
    .s_axi_bresp           (cl_ocl_bresp),
    .s_axi_bvalid          (cl_ocl_bvalid),
    .s_axi_bready          (ocl_cl_bready),
    .s_axi_araddr          (ocl_cl_araddr),
    .s_axi_arvalid         (ocl_cl_arvalid),
    .s_axi_arready         (cl_ocl_arready),
    .s_axi_rdata           (cl_ocl_rdata),
    .s_axi_rresp           (cl_ocl_rresp),
    .s_axi_rvalid          (cl_ocl_rvalid),
    .s_axi_rready          (ocl_cl_rready),
    .s_axis_dma_rx_tdata   (nw_dma_rx_tdata),
    .s_axis_dma_rx_tvalid  (nw_dma_rx_tvalid),
    .s_axis_dma_rx_tready  (nw_dma_rx_tready),
    .s_axis_dma_rx_tlast   (nw_dma_rx_tlast),
    .m_axis_oe_tdata       (nw_oe_tdata),
    .m_axis_oe_tvalid      (nw_oe_tvalid),
    .m_axis_oe_tlast       (nw_oe_tlast),
    .tx_laser_en           (nw_tx_laser_en),
    .bypass_relay_en       (nw_bypass_relay_en),
    .active_bank_out       (nw_active_bank_out),
    .effective_op_mode_out (nw_effective_op_mode)
  );

"""
new_txt, n = pattern.subn(shim_inst, txt, count=1)
assert n == 1, "Failed to patch OCL block in cl_nanowire.sv"
cl_sv.write_text(new_txt)

# Ensure nanowire_pkg.sv is compiled before the glob in synth_cl_nanowire.tcl
synth_tcl = cl_sv.parent.parent / "build/scripts/synth_cl_nanowire.tcl"
if synth_tcl.exists():
    st = synth_tcl.read_text()
    if "nanowire_pkg.sv" not in st:
        st = st.replace(
            "read_verilog -sv",
            "read_verilog -sv ${src_post_enc_dir}/nanowire_pkg.sv\nread_verilog -sv",
            1,
        )
        synth_tcl.write_text(st)
PY

cd "$CL_DIR/build/scripts"
FG=""
if python3 aws_build_dcp_from_cl.py --help 2>&1 | grep -q -- "--foreground"; then
    FG="--foreground"
fi
python3 aws_build_dcp_from_cl.py --cl cl_nanowire ${FG}
TAR_PATH=$(find "$CL_DIR/build/checkpoints" -name "*.Developer_CL.tar" | head -n 1 || true)
test -n "${TAR_PATH}"
ls -lh "${TAR_PATH}"
cp "${TAR_PATH}" ~/nanowire_dcp.Developer_CL.tar
REMOTE_EOF

echo "=== 7. Downloading DCP tarball & registering AWS F2 AFI ==="
mkdir -p "${OUT_DIR}"
scp "${SSH_OPTS[@]}" "${SSH_USER}@${PUBLIC_IP}:~/nanowire_dcp.Developer_CL.tar" "${OUT_DIR}/nanowire_${TS}.Developer_CL.tar"
DCP_TAR="${OUT_DIR}/nanowire_${TS}.Developer_CL.tar"
DCP_KEY="dcp/$(basename "${DCP_TAR}")"

aws s3 cp "${DCP_TAR}" "s3://${S3_BUCKET}/${DCP_KEY}" --region "${REGION}"
AFI_JSON=$(aws ec2 create-fpga-image \
    --region "${REGION}" \
    --name "nanowire-appliance-${TS}" \
    --description "Nanowire 1024-Symbol AI Trading Safety Appliance (cl_nanowire)" \
    --input-storage-location "Bucket=${S3_BUCKET},Key=${DCP_KEY}" \
    --logs-storage-location "Bucket=${S3_BUCKET},Key=logs/" \
    --output json)

echo "${AFI_JSON}" | tee "${OUT_DIR}/afi_${TS}.json"
echo "=== AWS F2 AFI registration submitted! Check status with: aws ec2 describe-fpga-images --region ${REGION} ==="
