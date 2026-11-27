output "trail_arn" {
  description = "The account trail. Named here so the deny boundary and the bootstrap stack's bucket policy can be checked against the trail that actually exists."
  value       = aws_cloudtrail.account.arn
}

output "detector_id" {
  description = "GuardDuty detector id, for the console link in ON-CALL.md and for anything that queries findings."
  value       = aws_guardduty_detector.this.id
}

output "alerts_topic_arn" {
  description = "Security alert topic in this platform's own region: detection tampering, GuardDuty findings, pause-switch writes."
  value       = aws_sns_topic.alerts.arn
}

output "global_alerts_topic_arn" {
  description = "Security alert topic in us-east-1, which is the only region IAM and STS events are delivered in. Separate because an EventBridge target must be in its rule's region."
  value       = aws_sns_topic.global_alerts.arn
}

output "enabled_protections" {
  description = "GuardDuty features that are on in this environment, so the difference between prod and staging is readable from an output rather than inferred from the plan."
  value       = [for feature, enabled in local.detector_features : feature if enabled]
}
