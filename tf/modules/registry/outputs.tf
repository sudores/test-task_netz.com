output "repository_url" {
  description = "Registry URL to push to and to pin digests against."
  value       = aws_ecr_repository.this.repository_url
}

output "repository_arn" {
  description = "Repository ARN, for scoping the deploy role's push permissions."
  value       = aws_ecr_repository.this.arn
}

output "registry_id" {
  description = "Registry (account) id."
  value       = aws_ecr_repository.this.registry_id
}
