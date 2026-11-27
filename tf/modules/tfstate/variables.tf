variable "bucket_name" {
  description = "Name of the Terraform state bucket in the state account."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.bucket_name))
    error_message = "bucket_name must be a valid S3 bucket name."
  }
}

variable "log_bucket_name" {
  description = "Bucket that receives server access logs for the state bucket."
  type        = string
}

variable "envs" {
  description = <<-EOT
    One entry per environment. Each entry gets its own role in the state
    account, scoped to its own key prefix, trusted only by that environment's
    Terraform exec role.
  EOT
  type = map(object({
    account_id     = string
    exec_role_name = string
  }))

  validation {
    condition     = alltrue([for e in var.envs : can(regex("^[0-9]{12}$", e.account_id))])
    error_message = "Each env must declare a 12-digit AWS account id."
  }

  validation {
    # Two environments sharing an account would make the identity derivation in
    # tf/main.tf ambiguous, so it is rejected here as well.
    condition     = length(distinct([for e in var.envs : e.account_id])) == length(var.envs)
    error_message = "Each environment must live in its own AWS account."
  }
}

variable "admin_principal_arns" {
  description = <<-EOT
    Principals allowed to touch state outside the per-env roles (break-glass).
    When non-empty, the bucket policy denies every principal that is neither one
    of these nor one of the per-env roles. Left empty, no such deny is written --
    an empty list must never lock the bucket to nobody.
  EOT
  type        = list(string)
  default     = []
}

variable "object_lock_retention_days" {
  description = "GOVERNANCE-mode retention applied to every state object version."
  type        = number
  default     = 7

  validation {
    condition     = var.object_lock_retention_days >= 1 && var.object_lock_retention_days <= 365
    error_message = "object_lock_retention_days must be between 1 and 365."
  }
}

variable "noncurrent_version_retention_days" {
  description = "How long superseded state versions are kept. Must exceed the object lock retention."
  type        = number
  default     = 90

  validation {
    condition     = var.noncurrent_version_retention_days > var.object_lock_retention_days
    error_message = "noncurrent_version_retention_days must be greater than object_lock_retention_days, or lifecycle expiry will fight the object lock."
  }
}

variable "tags" {
  description = "Tags applied to every resource."
  type        = map(string)
  default     = {}
}
