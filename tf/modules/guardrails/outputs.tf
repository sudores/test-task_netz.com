output "log_bucket_name" {
  description = "Account access-log bucket, passed to anything that should be logged."
  value       = aws_s3_bucket.logs.id
}

output "alerts_topic_arn" {
  description = "SNS topic carrying budget alerts."
  value       = aws_sns_topic.alerts.arn
}

output "alerts_kms_key_arn" {
  description = "Key the alert topics are encrypted with, whose policy grants the services that publish to them. Passed to anything else in this account that raises an alert, because an AWS managed key cannot be granted to a service publisher."
  value       = aws_kms_key.alerts.arn
}

output "deploy_toggle_parameter_arn" {
  description = "ARN of the deploy pause switch, for the deploy role's read-only grant."
  value       = aws_ssm_parameter.deploys_enabled.arn
}

output "deploy_toggle_parameter_name" {
  description = "Parameter name, for the pipeline to read."
  value       = aws_ssm_parameter.deploys_enabled.name
}

output "locked_environment" {
  description = "Environment recorded in state by the tripwire."
  value       = terraform_data.env_lock.output
}
