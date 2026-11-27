output "state_bucket" {
  description = "Value for `bucket` in envs/*.hcl."
  value       = module.tfstate.bucket_name
}

output "state_kms_key_alias" {
  description = "Value for `kms_key_id` in envs/*.hcl."
  value       = module.tfstate.kms_key_alias
}

output "env_state_role_arns" {
  description = "Values for `assume_role.role_arn` in envs/*.hcl."
  value       = module.tfstate.env_role_arns
}
