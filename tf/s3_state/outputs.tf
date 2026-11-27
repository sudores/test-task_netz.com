# Printed ready to paste, because the alternative is someone retyping a bucket
# name into a file that accepts no interpolation and cannot be validated.
output "backend_config" {
  description = "The contents of this environment's tf/envs/<env>/main.hcl, for whichever account this ran against."

  value = <<-HCL
    bucket       = "${aws_s3_bucket.state.id}"
    key          = "platform/terraform.tfstate"
    region       = "${data.aws_region.current.region}"
    encrypt      = true
    kms_key_id   = "${aws_kms_alias.state.name}"
    use_lockfile = true
  HCL
}

output "state_bucket" {
  description = "State bucket created in this account."
  value       = aws_s3_bucket.state.id
}

output "state_kms_key_alias" {
  description = "Alias for the state encryption key."
  value       = aws_kms_alias.state.name
}

# The three values the platform stack composes for itself rather than reading,
# because there is no output to read across a state boundary. Printed here so
# that a mismatch is something somebody can see side by side instead of
# discovering as an AccessDenied halfway through an apply.
output "evidence_bucket" {
  description = "CloudTrail destination. The platform stack's trail writes here and its exec role cannot."
  value       = aws_s3_bucket.evidence.id
}

output "evidence_kms_key_alias" {
  description = "Alias for the CloudTrail encryption key, which is what the trail is configured with."
  value       = aws_kms_alias.evidence.name
}

output "break_glass_role_arn" {
  description = "Human break-glass administrator. Named by the platform stack as the cluster's second access entry and as a protected role."
  value       = aws_iam_role.break_glass.arn
}
