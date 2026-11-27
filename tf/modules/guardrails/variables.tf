variable "name" {
  description = "Platform name for this environment, e.g. zenith-prod."
  type        = string
}

variable "env" {
  description = <<-EOT
    The environment this state belongs to, as derived from the authenticated
    account. This value is written into state and guarded: see the env_lock
    tripwire in main.tf.
  EOT
  type        = string

  validation {
    condition     = contains(["staging", "prod"], var.env)
    error_message = "env must be staging or prod. An unexpected value here means identity derivation failed -- check which account the credentials belong to."
  }
}

variable "daily_budget_usd" {
  description = "Daily spend that should never be exceeded without someone knowing."
  type        = number

  validation {
    condition     = var.daily_budget_usd > 0
    error_message = "daily_budget_usd must be positive."
  }
}

variable "budget_alert_at_percent" {
  description = "Fraction of the daily budget at which to alert, as a percentage."
  type        = number
  default     = 80

  validation {
    condition     = var.budget_alert_at_percent > 0 && var.budget_alert_at_percent <= 100
    error_message = "budget_alert_at_percent must be between 1 and 100."
  }
}

variable "budget_subscriber_emails" {
  description = "Addresses subscribed to budget alerts in addition to the SNS topic."
  type        = list(string)
  default     = []
}

variable "deploy_toggle_name" {
  description = "Name of the SSM parameter that gates production deploys."
  type        = string
  default     = "deploys_enabled"
}

variable "log_retention_days" {
  description = <<-EOT
    Retention for the account's access logs. Not an environment knob: retention
    is a property of the log, and staging's volume is a fraction of
    production's, so shortening it there saves pennies and costs you the one
    thing staging logs are for -- the history of what the pipeline did.
  EOT
  type        = number
  default     = 90
}

variable "tags" {
  description = "Tags applied to resources that support them."
  type        = map(string)
  default     = {}
}
