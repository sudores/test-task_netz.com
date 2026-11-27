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

output "trusted_workflow_refs" {
  description = "The job_workflow_ref values each role trusts, by role, surfaced so CI can assert the workflows it runs are the ones IAM expects."
  value       = local.workflow_refs
}
