terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.80.0, < 6.0.0"

      # This module needs two provider configurations, which is unusual here and
      # is not a stylistic choice: IAM and STS are global services, and their
      # CloudTrail events are delivered to EventBridge in us-east-1 only. A rule
      # watching for privilege escalation that is created in this platform's own
      # region matches nothing, forever, while looking exactly like a rule that
      # works. See the global-region section of main.tf.
      configuration_aliases = [aws.global_events]
    }
  }
}
