output "bucket_name" {
  description = "State bucket name, for the backend configuration files in envs/."
  value       = aws_s3_bucket.state.id
}

output "kms_key_arn" {
  description = "State encryption key ARN."
  value       = aws_kms_key.state.arn
}

output "kms_key_alias" {
  description = "Stable alias to reference in backend configuration instead of the key id."
  value       = aws_kms_alias.state.name
}

output "env_role_arns" {
  description = "Per-environment state role ARNs, for the assume_role block in each backend file."
  value       = { for name, role in aws_iam_role.env : name => role.arn }
}
