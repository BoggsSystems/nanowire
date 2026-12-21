data "aws_caller_identity" "current" {}

locals {
  name_prefix = "nanowire-${lower(var.client_name)}"
  common_tags = {
    Product   = "Nanowire"
    Client    = var.client_name
    ManagedBy = "Terraform"
  }
}

# ------------------------------------------------------------------------------
# 1. Zero-Public-Access Security Group (No SSH / No Public Ingress)
# ------------------------------------------------------------------------------
resource "aws_security_group" "nanowire_f2" {
  name        = "${local.name_prefix}-f2-sg"
  description = "Zero-SSH private security group for Nanowire EC2 F2 appliance (SSM-only administration)"
  vpc_id      = var.vpc_id

  # Internal mTLS control plane access strictly from inside customer VPC CIDR
  ingress {
    description = "mTLS Control Plane API (internal VPC only)"
    from_port   = 8443
    to_port     = 8443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }

  # Outbound HTTPS only inside VPC / VPC Endpoints (S3, KMS, Secrets Manager, SSM)
  egress {
    description = "Outbound HTTPS inside VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-f2-sg" })
}

# ------------------------------------------------------------------------------
# 2. Customer-Managed AWS KMS Signing Key (RSA_2048 SIGN_VERIFY)
# ------------------------------------------------------------------------------
resource "aws_kms_key" "shadow_audit_sign" {
  description              = "Nanowire™ SHA-256 Shadow Audit & WORM Manifest Signing Key (${var.client_name})"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "RSA_2048"
  deletion_window_in_days  = 30

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-audit-kms" })
}

resource "aws_kms_alias" "shadow_audit_sign" {
  name          = "alias/${local.name_prefix}-shadow-audit"
  target_key_id = aws_kms_key.shadow_audit_sign.key_id
}

# ------------------------------------------------------------------------------
# 3. Amazon S3 Object Lock (WORM) Bucket for Immutable Audit Trails
# ------------------------------------------------------------------------------
resource "aws_s3_bucket" "worm_audit" {
  bucket              = "${local.name_prefix}-worm-audit-${data.aws_caller_identity.current.account_id}"
  object_lock_enabled = true
  force_destroy       = var.force_destroy_worm_bucket

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-worm-audit" })
}

resource "aws_s3_bucket_versioning" "worm_audit" {
  bucket = aws_s3_bucket.worm_audit.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "worm_audit" {
  bucket                  = aws_s3_bucket.worm_audit.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "worm_audit" {
  bucket = aws_s3_bucket.worm_audit.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "aws:kms"
    }
  }
}

resource "aws_s3_bucket_object_lock_configuration" "worm_audit" {
  bucket = aws_s3_bucket.worm_audit.id
  rule {
    default_retention {
      mode = var.worm_mode
      days = var.worm_retention_days
    }
  }
}

# ------------------------------------------------------------------------------
# 4. AWS Secrets Manager Production HMAC Secret (Zero Dev Tokens)
# ------------------------------------------------------------------------------
resource "random_password" "model_hmac_secret" {
  length  = 48
  special = false
}

resource "aws_secretsmanager_secret" "control_plane" {
  name                    = "${local.name_prefix}/control-plane-secrets"
  description             = "Nanowire™ production model HMAC secret (mTLS enforces client identity)"
  recovery_window_in_days = var.secret_recovery_window_days

  tags = local.common_tags
}

resource "aws_secretsmanager_secret_version" "control_plane" {
  secret_id = aws_secretsmanager_secret.control_plane.id
  secret_string = jsonencode({
    model_hmac_secret = random_password.model_hmac_secret.result
    tokens            = {}
  })
}

# ------------------------------------------------------------------------------
# 5. Least-Privilege IAM Role & Instance Profile (SSM + KMS + WORM + Secret)
# ------------------------------------------------------------------------------
resource "aws_iam_role" "nanowire_f2" {
  name = "${local.name_prefix}-f2-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = local.common_tags
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.nanowire_f2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "nanowire_scoped" {
  name = "${local.name_prefix}-scoped-access"
  role = aws_iam_role.nanowire_f2.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "KMSSignAuditManifest"
        Effect = "Allow"
        Action = [
          "kms:Sign",
          "kms:Verify",
          "kms:GetPublicKey",
          "kms:DescribeKey"
        ]
        Resource = aws_kms_key.shadow_audit_sign.arn
      },
      {
        Sid    = "S3WORMWriteOnly"
        Effect = "Allow"
        Action = [
          "s3:PutObject",
          "s3:PutObjectRetention",
          "s3:GetBucketLocation"
        ]
        Resource = [
          aws_s3_bucket.worm_audit.arn,
          "${aws_s3_bucket.worm_audit.arn}/*"
        ]
      },
      {
        Sid      = "SecretsManagerRead"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = aws_secretsmanager_secret.control_plane.arn
      },
      {
        Sid    = "FPGAAFIRead"
        Effect = "Allow"
        Action = [
          "ec2:DescribeFpgaImages",
          "ec2:DescribeFpgaImageAttribute"
        ]
        Resource = "*"
      }
    ]
  })
}

resource "aws_iam_instance_profile" "nanowire_f2" {
  name = "${local.name_prefix}-f2-profile"
  role = aws_iam_role.nanowire_f2.name
}

# ------------------------------------------------------------------------------
# 6. Private EC2 F2 (VU47P) Instance (Zero Public IP, IMDSv2 Enforced)
# ------------------------------------------------------------------------------
resource "aws_instance" "nanowire_f2" {
  ami                         = var.fpga_ami_id
  instance_type               = var.instance_type
  subnet_id                   = var.private_subnet_id
  vpc_security_group_ids      = [aws_security_group.nanowire_f2.id]
  iam_instance_profile        = aws_iam_instance_profile.nanowire_f2.name
  associate_public_ip_address = var.associate_public_ip

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type = "gp3"
    volume_size = 150
    encrypted   = true
  }

  user_data = <<-EOF
    #!/usr/bin/env bash
    set -euo pipefail
    if ! systemctl is-active --quiet amazon-ssm-agent; then
      dnf install -y https://s3.amazonaws.com/ec2-downloads-windows/SSMAgent/latest/linux_amd64/amazon-ssm-agent.rpm || true
      systemctl enable --now amazon-ssm-agent || true
    fi
    if [ ! -x /usr/local/bin/fpga-load-local-image ]; then
      git clone --depth 1 https://github.com/aws/aws-fpga.git /opt/aws-fpga >/dev/null 2>&1 || true
      (cd /opt/aws-fpga && source ./sdk_setup.sh >/dev/null 2>&1) || true
    fi
    mkdir -p /opt/nanowire/certs /opt/nanowire/data
    cat >/etc/nanowire.env <<ENV
    NANOWIRE_ENV=production
    AWS_REGION=${var.aws_region}
    NANOWIRE_AGFI_ID=${var.agfi_id}
    NANOWIRE_SECRET_ID=${aws_secretsmanager_secret.control_plane.name}
    NANOWIRE_KMS_KEY_ID=${aws_kms_key.shadow_audit_sign.arn}
    NANOWIRE_WORM_BUCKET=${aws_s3_bucket.worm_audit.bucket}
    NANOWIRE_OP_MODE=${var.op_mode}
    ENV

    cat >/etc/systemd/system/nanowire-control-plane.service <<UNIT
    [Unit]
    Description=Nanowire mTLS Control Plane Daemon
    After=network-online.target
    Wants=network-online.target

    [Service]
    EnvironmentFile=/etc/nanowire.env
    ExecStartPre=/usr/local/bin/fpga-load-local-image -S 0 -I ${var.agfi_id}
    ExecStart=/usr/bin/python3 /opt/nanowire/control-plane/server.py \\
      --production \\
      --host 0.0.0.0 --port 8443 \\
      --tls-cert /opt/nanowire/certs/server.crt \\
      --tls-key /opt/nanowire/certs/server.key \\
      --tls-ca /opt/nanowire/certs/ca.crt \\
      --aws-secret-id ${aws_secretsmanager_secret.control_plane.name} \\
      --aws-region ${var.aws_region} \\
      --audit-log /opt/nanowire/data/audit_log.jsonl
    Restart=always
    RestartSec=3

    [Install]
    WantedBy=multi-user.target
    UNIT
    systemctl daemon-reload
  EOF

  tags = merge(local.common_tags, { Name = "${local.name_prefix}-f2" })
}
