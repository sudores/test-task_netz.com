output "oidc_provider_arn" {
  description = "GitHub OIDC provider ARN in this account."
  value       = aws_iam_openid_connect_provider.github.arn
}

output "terraform_exec_role_arn" {
  description = "Role the terraform workflow assumes. Also the cluster's only admin access entry."
  value       = aws_iam_role.terraform_exec.arn
}

output "deploy_role_arn" {
  description = "Role the build workflow assumes to publish images."
  value       = aws_iam_role.deploy.arn
}

output "permissions_boundary_policy_arn" {
  description = <<-EOT
    The boundary every role this platform creates must carry. Pass it to every
    module that creates an IAM role: the terraform role is refused CreateRole
    for any role that does not have exactly this boundary attached, so a module
    that does not set it cannot be applied.
  EOT
  value       = aws_iam_policy.boundary.arn
}

output "trusted_workflow_refs" {
  description = "The job_workflow_ref values each role trusts, by role, surfaced so CI can assert the workflows it runs are the ones IAM expects."
  value       = local.workflow_refs
}
