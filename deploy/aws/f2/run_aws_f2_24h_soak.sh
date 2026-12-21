#!/usr/bin/env bash
set -euo pipefail

# Self-terminating 24-Hour Continuous Live Market Silicon Soak on AWS f2.6xlarge (us-east-1).
# - Reuses existing nanowire-shadow-audit-<account> S3 WORM bucket & alias/nanowire-shadow-audit KMS key.
# - Flashes agfi-02b84d9bef5268a3b + loads calibrated Bank 1 (CRC-16 0x06B7).
# - Streams live Deribit BTC-PERPETUAL & ETH-PERPETUAL ticks for 24h, seals with KMS + S3 WORM,
#   and ALWAYS terminates via InstanceInitiatedShutdownBehavior=terminate + `shutdown -h +1470` failsafe.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
OUT_DIR="${SCRIPT_DIR}/afi_out"
mkdir -p "${OUT_DIR}"

REGION="${AWS_REGION:-us-east-1}"
AMI_ID="${AWS_FPGA_AMI:-ami-00a9175da40155cbe}"
AGFI_ID="${AWS_F2_AGFI:-agfi-02b84d9bef5268a3b}"
DURATION_HOURS="${SOAK_DURATION_HOURS:-24}"
ACCOUNT_ID="$(aws sts get-caller-identity --query 'Account' --output text)"
WORM_BUCKET="nanowire-shadow-audit-${ACCOUNT_ID}"
KMS_KEY_ID="alias/nanowire-shadow-audit"
RUN_ID="soak-$(date -u +%Y%m%d-%H%M%S)"
S3_PREFIX="soak_24h/${RUN_ID}"

echo "=== 1. Ensuring IAM Role & Instance Profile (nanowire-f2-soak-profile) ==="
ROLE_NAME="nanowire-f2-soak-role"
PROFILE_NAME="nanowire-f2-soak-profile"
if ! aws iam get-role --role-name "${ROLE_NAME}" >/dev/null 2>&1; then
    aws iam create-role --role-name "${ROLE_NAME}" --assume-role-policy-document '{
      "Version":"2012-10-17",
      "Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]
    }' >/dev/null
fi
aws iam attach-role-policy --role-name "${ROLE_NAME}" --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null 2>&1 || true
aws iam put-role-policy --role-name "${ROLE_NAME}" --policy-name nanowire-soak-scoped --policy-document "{
  \"Version\":\"2012-10-17\",
  \"Statement\":[
    {\"Effect\":\"Allow\",\"Action\":[\"kms:Sign\",\"kms:GetPublicKey\",\"kms:DescribeKey\"],\"Resource\":\"*\"},
    {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:PutObjectRetention\",\"s3:ListBucket\"],\"Resource\":[\"arn:aws:s3:::${WORM_BUCKET}\",\"arn:aws:s3:::${WORM_BUCKET}/*\"]}
  ]
}" >/dev/null
if ! aws iam get-instance-profile --instance-profile-name "${PROFILE_NAME}" >/dev/null 2>&1; then
    aws iam create-instance-profile --instance-profile-name "${PROFILE_NAME}" >/dev/null
    aws iam add-role-to-instance-profile --instance-profile-name "${PROFILE_NAME}" --role-name "${ROLE_NAME}" >/dev/null
    sleep 8
fi

echo "=== 2. Uploading soak bundle to s3://${WORM_BUCKET}/${S3_PREFIX}/bundle/ ==="
aws s3 cp "${REPO_ROOT}/tools/f2_24h_live_soak.py" "s3://${WORM_BUCKET}/${S3_PREFIX}/bundle/f2_24h_live_soak.py" --region "${REGION}"
aws s3 cp "${REPO_ROOT}/spec/nanowire.json" "s3://${WORM_BUCKET}/${S3_PREFIX}/bundle/nanowire.json" --region "${REGION}"

echo "=== 3. Ensuring zero-ingress security group ==="
VPC_ID="$(aws ec2 describe-vpcs --region "${REGION}" --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)"
SG_ID="$(aws ec2 describe-security-groups --region "${REGION}" --filters Name=vpc-id,Values="${VPC_ID}" Name=group-name,Values=nanowire-f2-soak-sg --query 'SecurityGroups[0].GroupId' --output text)"
if [[ -z "${SG_ID}" || "${SG_ID}" == "None" ]]; then
    SG_ID="$(aws ec2 create-security-group --region "${REGION}" --group-name nanowire-f2-soak-sg --description "Zero-ingress SG for Nanowire 24h F2 soak (SSM only)" --vpc-id "${VPC_ID}" --query 'GroupId' --output text)"
fi

USER_DATA="$(cat <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Hard OS failsafe: force poweroff (= EC2 terminate) after 24h 30m regardless of script state
shutdown -h +1470 "Nanowire 24h soak hard failsafe" || true

if ! systemctl is-active --quiet amazon-ssm-agent; then
  dnf install -y https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/linux_amd64/amazon-ssm-agent.rpm >/dev/null 2>&1 || true
  systemctl enable --now amazon-ssm-agent || true
fi

if [ ! -x /usr/local/bin/fpga-load-local-image ]; then
  git clone --depth 1 https://github.com/aws/aws-fpga.git /opt/aws-fpga >/dev/null 2>&1 || true
  (cd /opt/aws-fpga && source ./sdk_setup.sh >/dev/null 2>&1) || true
fi

/usr/local/bin/fpga-clear-local-image -S 0 >/dev/null 2>&1 || true
/usr/local/bin/fpga-load-local-image -S 0 -I ${AGFI_ID}

mkdir -p /opt/nanowire/tools /opt/nanowire/spec /opt/nanowire/soak_out
aws s3 cp "s3://${WORM_BUCKET}/${S3_PREFIX}/bundle/f2_24h_live_soak.py" /opt/nanowire/tools/f2_24h_live_soak.py --region "${REGION}"
aws s3 cp "s3://${WORM_BUCKET}/${S3_PREFIX}/bundle/nanowire.json" /opt/nanowire/spec/nanowire.json --region "${REGION}"

cat >/etc/systemd/system/nanowire-24h-soak.service <<UNIT
[Unit]
Description=Nanowire 24h Live Market Silicon Soak
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /opt/nanowire/tools/f2_24h_live_soak.py --spec /opt/nanowire/spec/nanowire.json --duration-hours ${DURATION_HOURS} --out-dir /opt/nanowire/soak_out --agfi-id ${AGFI_ID} --kms-key-id ${KMS_KEY_ID} --worm-bucket ${WORM_BUCKET} --s3-prefix ${S3_PREFIX} --region ${REGION}
ExecStopPost=/usr/sbin/poweroff
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl start --no-block nanowire-24h-soak.service
EOF
)"

echo "=== 4. Launching self-terminating f2.6xlarge (${RUN_ID}) ==="
INSTANCE_ID="$(aws ec2 run-instances \
  --region "${REGION}" \
  --image-id "${AMI_ID}" \
  --instance-type f2.6xlarge \
  --security-group-ids "${SG_ID}" \
  --iam-instance-profile Name="${PROFILE_NAME}" \
  --instance-initiated-shutdown-behavior terminate \
  --block-device-mappings '[{"DeviceName":"/dev/sda1","Ebs":{"VolumeSize":150,"VolumeType":"gp3","Encrypted":true,"DeleteOnTermination":true}}]' \
  --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=nanowire-${RUN_ID}},{Key=AutoTerminate,Value=24h}]" \
  --user-data "${USER_DATA}" \
  --query 'Instances[0].InstanceId' \
  --output text)"

cat >"${OUT_DIR}/soak_24h_active.json" <<JSON
{
  "run_id": "${RUN_ID}",
  "region": "${REGION}",
  "instance_id": "${INSTANCE_ID}",
  "agfi_id": "${AGFI_ID}",
  "duration_hours": ${DURATION_HOURS},
  "worm_bucket": "${WORM_BUCKET}",
  "s3_prefix": "${S3_PREFIX}",
  "launched_utc": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON

echo "LAUNCHED: instance_id=${INSTANCE_ID} run_id=${RUN_ID}"
echo "PROGRESS_S3: s3://${WORM_BUCKET}/${S3_PREFIX}/live_progress.json"
