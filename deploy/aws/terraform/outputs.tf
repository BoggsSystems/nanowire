output "instance_id" {
  description = "Private EC2 F2 instance ID."
  value       = aws_instance.nanowire_f2.id
}

output "private_ip" {
  description = "Private IP address inside customer VPC."
  value       = aws_instance.nanowire_f2.private_ip
}

output "kms_key_arn" {
  description = "Customer-managed KMS signing key ARN for SHA-256 WORM manifests."
  value       = aws_kms_key.shadow_audit_sign.arn
}

output "worm_bucket_name" {
  description = "Amazon S3 Object Lock (WORM) bucket storing immutable audit trails."
  value       = aws_s3_bucket.worm_audit.bucket
}

output "secrets_manager_arn" {
  description = "AWS Secrets Manager ARN holding production model HMAC secret."
  value       = aws_secretsmanager_secret.control_plane.arn
}

output "ssm_connect_command" {
  description = "Zero-SSH administrative login via AWS SSM Session Manager."
  value       = "aws ssm start-session --region ${var.aws_region} --target ${aws_instance.nanowire_f2.id}"
}
