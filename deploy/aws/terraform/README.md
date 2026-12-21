# Nanowire™ — Customer Zero-Egress AWS VPC Deployment (Terraform)

Deploys a private-subnet **AWS EC2 F2 (`f2.6xlarge` / VU47P)** Nanowire™ appliance inside a customer's own VPC with:
- **Zero public IP & zero SSH port 22** (administered solely via **AWS SSM Session Manager**).
- **Mandatory mTLS + AWS Secrets Manager** (`NANOWIRE_ENV=production` refuses dev tokens).
- **Customer-managed AWS KMS signing key** (`SIGN_VERIFY` `RSA_2048`).
- **Amazon S3 Object Lock (WORM)** bucket for immutable Shadow Audit & Risk logs.

## Quick Start
```bash
cd deploy/aws/terraform
terraform init
terraform apply \
  -var="aws_region=eu-west-1" \
  -var="client_name=keyrock" \
  -var="vpc_id=vpc-xxxxxxxx" \
  -var="private_subnet_id=subnet-xxxxxxxx" \
  -var="fpga_ami_id=ami-xxxxxxxx" \
  -var="agfi_id=agfi-02b84d9bef5268a3b"
```

Connect without SSH:
```bash
aws ssm start-session --region eu-west-1 --target <instance_id>
```
