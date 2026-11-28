output "endpoint" {
  description = "Host:port of the writer. Resolves only inside the VPC -- the instance is not publicly accessible."
  value       = aws_db_instance.this.endpoint
}

output "address" {
  description = "Hostname without the port, for clients that want them separately."
  value       = aws_db_instance.this.address
}

output "port" {
  description = "Postgres port."
  value       = aws_db_instance.this.port
}

output "db_name" {
  description = "Initial database name."
  value       = aws_db_instance.this.db_name
}

output "app_username" {
  description = "The Postgres role the application authenticates as over IAM. Still has to be created with SQL -- see README.md."
  value       = var.app_username
}

output "security_group_id" {
  description = "The instance's security group, for anything that needs to be allowed to it later."
  value       = aws_security_group.db.id
}

output "kms_key_arn" {
  description = "The CMK encrypting storage, snapshots, Performance Insights and the master user's secret. A cross-account snapshot copy needs a grant on this."
  value       = aws_kms_key.db.arn
}

output "master_user_secret_arn" {
  description = <<-EOT
    Secrets Manager secret holding the RDS-managed master password.

    The ARN only. Not the value, and not marked sensitive, because an ARN is not
    a secret -- reading the secret requires IAM permission this module grants
    to nobody. Migrations fetch it at run time; nothing stores it.
  EOT
  value       = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "resource_id" {
  description = "The dbi-resource-id. This, not the identifier, is what rds-db:connect ARNs name -- so it is what an audit of database access has to match against."
  value       = aws_db_instance.this.resource_id
}

output "connect_policy_arn" {
  description = "The rds-db:connect policy, already attached to the workload role. Exposed so a migration job's role can reuse it rather than redefining the grant."
  value       = aws_iam_policy.connect.arn
}
