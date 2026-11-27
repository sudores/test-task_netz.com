# Only what something downstream actually consumes: the pipeline needs the
# registry and the roles, and whoever is holding the pager needs to know what to
# reach for. Nothing is exported "just in case".

output "env" {
  description = "Environment this state belongs to, derived from the authenticated account."
  value       = local.env
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.cluster.cluster_name
}

output "app_fqdn" {
  description = "Public hostname of the checkout API."
  value       = module.edge.fqdn
}

output "registry_url" {
  description = "ECR repository the build workflow pushes to in this account."
  value       = module.registry.repository_url
}

output "terraform_exec_role_arn" {
  description = "Role the terraform workflow assumes. Also the cluster's only admin access entry."
  value       = module.cicd_identity.terraform_exec_role_arn
}

output "deploy_role_arn" {
  description = "Role the build workflow assumes to publish images."
  value       = module.cicd_identity.deploy_role_arn
}

output "deploy_toggle_parameter_name" {
  description = "SSM parameter the pipeline reads before promoting. Set it to false to pause deploys."
  value       = module.guardrails.deploy_toggle_parameter_name
}

output "merchant_hostname_status" {
  description = "Cloudflare for SaaS status per merchant domain. Pending is normal until the merchant points DNS at us."
  value       = module.edge.merchant_hostname_status
}

# Postgres is a stub, per the brief: nothing is provisioned. The intended shape
# lives here, at its only point of use, so the sizing is reviewable and
# ON-CALL.md can cite real numbers instead of intentions.
output "postgres_stub" {
  description = "What would be provisioned if the database existed. Nothing is created."

  value = {
    subnet_tier = "isolated" # tf/modules/network's no-egress subnets
    iam_auth    = true       # no password in Secrets Manager to rotate or leak

    instance_class        = { prod = "db.r6g.large", staging = "db.t4g.medium" }[local.env]
    storage_gb            = { prod = 200, staging = 50 }[local.env]
    multi_az              = local.env == "prod"
    backup_retention_days = { prod = 14, staging = 7 }[local.env]
  }
}
