# Narrow on purpose: callers get identifiers they legitimately need to wire the
# service account and the CDN origin, and nothing that would let them reach
# around the module's interface.

output "bucket_id" {
  description = "Name of the asset bucket."
  value       = aws_s3_bucket.assets.id
}

output "bucket_arn" {
  description = "ARN of the asset bucket."
  value       = aws_s3_bucket.assets.arn
}

output "bucket_regional_domain_name" {
  description = "Regional endpoint, for use as an origin behind the edge."
  value       = aws_s3_bucket.assets.bucket_regional_domain_name
}

output "reader_role_name" {
  description = <<-EOT
    Name of the workload's IRSA role.

    The name as well as the ARN, because an IAM attachment takes the name while
    a trust policy takes the ARN -- and the workload has exactly one runtime
    identity, since a Kubernetes service account carries only one role-arn
    annotation. So every grant the application needs lands on this role, and
    modules/rds attaches `rds-db:connect` to it by this name.
  EOT
  value       = aws_iam_role.assets_reader.name
}

output "reader_role_arn" {
  description = "ARN to annotate on the service account as eks.amazonaws.com/role-arn."
  value       = aws_iam_role.assets_reader.arn
}

output "service_account_annotation" {
  description = "Ready-made annotation map for the consuming service account."
  value = {
    "eks.amazonaws.com/role-arn" = aws_iam_role.assets_reader.arn
  }
}
