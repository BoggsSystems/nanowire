#!/usr/bin/env bash
set -euo pipefail

# Multi-region encrypted AWS F2 AFI replication & per-customer sharing helper.
# Usage:
#   ./replicate_agfi.sh status --region us-east-1 --afi-id afi-070b18a432cbbd7e9
#   ./replicate_agfi.sh replicate --source-region us-east-1 --dest-region eu-west-1 --afi-id afi-070b18a432cbbd7e9
#   ./replicate_agfi.sh share --region eu-west-1 --afi-id afi-xxxx --account-id 123456789012
#   ./replicate_agfi.sh revoke --region eu-west-1 --afi-id afi-xxxx --account-id 123456789012

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${SCRIPT_DIR}/afi_out"
mkdir -p "${OUT_DIR}"

CMD="${1:-}"
if [[ -z "${CMD}" ]]; then
    echo "Usage: $0 {status|replicate|share|revoke} [options]" >&2
    exit 2
fi
shift

REGION="us-east-1"
SOURCE_REGION="us-east-1"
DEST_REGION="eu-west-1"
AFI_ID="afi-070b18a432cbbd7e9"
ACCOUNT_ID=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --region) REGION="$2"; shift 2 ;;
        --source-region) SOURCE_REGION="$2"; shift 2 ;;
        --dest-region) DEST_REGION="$2"; shift 2 ;;
        --afi-id) AFI_ID="$2"; shift 2 ;;
        --account-id) ACCOUNT_ID="$2"; shift 2 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
done

case "${CMD}" in
    status)
        aws ec2 describe-fpga-images \
            --region "${REGION}" \
            --fpga-image-ids "${AFI_ID}" \
            --query 'FpgaImages[0].{FpgaImageId:FpgaImageId,FpgaImageGlobalId:FpgaImageGlobalId,State:State.Code,Public:Public,Name:Name}' \
            --output json
        aws ec2 describe-fpga-image-attribute \
            --region "${REGION}" \
            --fpga-image-id "${AFI_ID}" \
            --attribute loadPermission \
            --output json
        ;;
    replicate)
        echo "Copying ${AFI_ID} from ${SOURCE_REGION} -> ${DEST_REGION}..."
        NEW_AFI_ID="$(aws ec2 copy-fpga-image \
            --region "${DEST_REGION}" \
            --source-fpga-image-id "${AFI_ID}" \
            --source-region "${SOURCE_REGION}" \
            --name "nanowire-f2-${DEST_REGION}" \
            --query 'FpgaImageId' \
            --output text)"
        echo "Copied AFI ID in ${DEST_REGION}: ${NEW_AFI_ID}"
        aws ec2 describe-fpga-images \
            --region "${DEST_REGION}" \
            --fpga-image-ids "${NEW_AFI_ID}" \
            --query 'FpgaImages[0].{FpgaImageId:FpgaImageId,FpgaImageGlobalId:FpgaImageGlobalId,State:State.Code}' \
            --output json | tee "${OUT_DIR}/afi_${DEST_REGION}.json"
        ;;
    share)
        if [[ -z "${ACCOUNT_ID}" ]]; then
            echo "--account-id is required for share" >&2
            exit 2
        fi
        aws ec2 modify-fpga-image-attribute \
            --region "${REGION}" \
            --fpga-image-id "${AFI_ID}" \
            --attribute loadPermission \
            --operation-type add \
            --user-ids "${ACCOUNT_ID}"
        echo "Granted loadPermission for ${AFI_ID} (${REGION}) to AWS account ${ACCOUNT_ID}"
        ;;
    revoke)
        if [[ -z "${ACCOUNT_ID}" ]]; then
            echo "--account-id is required for revoke" >&2
            exit 2
        fi
        aws ec2 modify-fpga-image-attribute \
            --region "${REGION}" \
            --fpga-image-id "${AFI_ID}" \
            --attribute loadPermission \
            --operation-type remove \
            --user-ids "${ACCOUNT_ID}"
        echo "Revoked loadPermission for ${AFI_ID} (${REGION}) from AWS account ${ACCOUNT_ID}"
        ;;
    *)
        echo "Unknown command: ${CMD}" >&2
        exit 2
        ;;
esac
