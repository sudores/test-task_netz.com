# Printed ready to paste, because the alternative is someone retyping a bucket
# name into a file that accepts no interpolation and cannot be validated.
output "backend_config" {
  description = "The contents of this environment's tf/envs/<env>/main.hcl, for whichever account this ran against."

  value = <<-HCL
    bucket       = "${aws_s3_bucket.state.id}"
    key          = "platform/terraform.tfstate"
    region       = "${data.aws_region.current.name}"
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
