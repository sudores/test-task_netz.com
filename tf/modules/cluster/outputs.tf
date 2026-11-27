output "cluster_name" {
  description = "Cluster name."
  value       = module.eks.cluster_name
}

output "api_endpoint" {
  description = "Kubernetes API endpoint."
  value       = module.eks.cluster_endpoint
}

output "certificate_authority_data" {
  description = "Base64 cluster CA, for provider configuration."
  value       = module.eks.cluster_certificate_authority_data
}

output "oidc_provider_arn" {
  description = "IAM OIDC provider ARN, the federated principal for every IRSA role."
  value       = module.eks.oidc_provider_arn
}

output "node_security_group_id" {
  description = "Security group attached to managed nodes."
  value       = module.eks.node_security_group_id
}

output "kms_key_arn" {
  description = "Key used for secret envelope encryption."
  value       = module.eks.kms_key_arn
}
