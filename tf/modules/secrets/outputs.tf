output "secret_arns" {
  description = "Secret ARNs by logical name."
  value       = { for name, secret in aws_secretsmanager_secret.this : name => secret.arn }
}

output "secret_names" {
  description = "Fully qualified secret names, for ExternalSecret manifests."
  value       = { for name, secret in aws_secretsmanager_secret.this : name => secret.name }
}

output "kms_key_arn" {
  description = "Key protecting the secrets. Disabling it revokes read access platform-wide."
  value       = aws_kms_key.secrets.arn
}

output "operator_role_arn" {
  description = "IRSA role ARN to annotate on the External Secrets Operator service account."
  value       = aws_iam_role.operator.arn
}
