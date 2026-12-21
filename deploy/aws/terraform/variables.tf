variable "aws_region" {
  description = "AWS region where the customer VPC and EC2 F2 instance reside (e.g. us-east-1 or eu-west-1)."
  type        = string
  default     = "us-east-1"
}

variable "vpc_id" {
  description = "Customer private VPC ID for zero-egress Nanowire™ deployment."
  type        = string
}

variable "private_subnet_id" {
  description = "Private subnet ID inside vpc_id (no public IP / no Internet Gateway route required when VPC endpoints are present)."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR block allowed for internal control-plane / shadow feed traffic."
  type        = string
  default     = "10.0.0.0/8"
}

variable "client_name" {
  description = "Short alphanumeric client identifier used to namespace KMS, S3 WORM, and Secrets Manager resources."
  type        = string
}

variable "agfi_id" {
  description = "Encrypted Nanowire™ AWS FPGA Global Image ID (AGFI) replicated to the target region."
  type        = string
  default     = "agfi-02b84d9bef5268a3b"
}

variable "fpga_ami_id" {
  description = "AWS FPGA Developer / Runtime AMI ID in var.aws_region."
  type        = string
}

variable "instance_type" {
  description = "AWS EC2 F2 instance type hosting AMD Virtex UltraScale+ VU47P silicon."
  type        = string
  default     = "f2.6xlarge"
}

variable "worm_retention_days" {
  description = "Amazon S3 Object Lock retention period in days for signed shadow/live audit trails."
  type        = number
  default     = 365
}

variable "worm_mode" {
  description = "Amazon S3 Object Lock mode: GOVERNANCE or COMPLIANCE."
  type        = string
  default     = "GOVERNANCE"
  validation {
    condition     = contains(["GOVERNANCE", "COMPLIANCE"], var.worm_mode)
    error_message = "worm_mode must be GOVERNANCE or COMPLIANCE."
  }
}

variable "op_mode" {
  description = "Initial Nanowire™ operating mode (SHADOW_TAP recommended for 48-hour VPC Shadow Audit)."
  type        = string
  default     = "SHADOW_TAP"
  validation {
    condition     = contains(["SHADOW_TAP", "RISK_FIREWALL_ONLY", "FULL_SHIELD"], var.op_mode)
    error_message = "op_mode must be SHADOW_TAP, RISK_FIREWALL_ONLY, or FULL_SHIELD."
  }
}

variable "associate_public_ip" {
  description = "Keep false in private customer VPCs; set true only for ephemeral smoke tests without a NAT gateway."
  type        = bool
  default     = false
}

variable "force_destroy_worm_bucket" {
  description = "Keep false in production; set true only for ephemeral test teardown."
  type        = bool
  default     = false
}

variable "secret_recovery_window_days" {
  description = "Secrets Manager recovery window (7-30 in production; 0 for immediate smoke-test cleanup)."
  type        = number
  default     = 7
}
