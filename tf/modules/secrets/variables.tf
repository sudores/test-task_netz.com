variable "name" {
  description = "Platform name for this environment, e.g. zenith-prod."
  type        = string
}

variable "secret_names" {
  description = <<-EOT
    Logical secret names to create containers for. Defaulted here because these
    are the platform's secrets: the checkout service's own configuration, and
    the Cloudflare token external-dns uses to maintain the zone.
  EOT
  type        = list(string)
  default     = ["checkout", "cloudflare"]

  validation {
    condition     = length(var.secret_names) > 0
    error_message = "secret_names must not be empty."
  }
}

variable "recovery_window_days" {
  description = "Days a deleted secret can be restored. 0 deletes immediately, which is rarely what anyone wants at 3am."
  type        = number
  default     = 30

  validation {
    condition     = var.recovery_window_days == 0 || (var.recovery_window_days >= 7 && var.recovery_window_days <= 30)
    error_message = "recovery_window_days must be 0, or between 7 and 30."
  }
}

variable "oidc_provider_arn" {
  description = "Cluster OIDC provider ARN. The issuer is derived from it -- see the local in main.tf."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:oidc-provider/", var.oidc_provider_arn))
    error_message = "oidc_provider_arn must be an IAM OIDC provider ARN."
  }
}

variable "operator_service_account" {
  description = "Service account of the secrets operator that reads these secrets."
  type = object({
    namespace = string
    name      = string
  })

  default = {
    namespace = "external-secrets"
    name      = "external-secrets"
  }
}

variable "tags" {
  description = "Tags applied to resources that support them."
  type        = map(string)
  default     = {}
}

variable "permissions_boundary_arn" {
  description = <<-EOT
    Permissions boundary attached to every IAM role this module creates.

    Required rather than optional-with-a-null-default, deliberately. The
    pipeline role's own boundary conditions iam:CreateRole on the new role
    carrying this exact policy, so a module that quietly skipped it would not
    create a role with slightly less protection -- it would fail the apply at
    CreateRole, part-way through, which is how half-built infrastructure
    happens. Making it required moves that failure to plan time, where it is a
    missing argument rather than an AccessDenied mid-run.
  EOT
  type        = string

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:policy/", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be an IAM policy ARN."
  }
}
