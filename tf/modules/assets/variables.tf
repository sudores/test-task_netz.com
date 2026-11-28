# ---------------------------------------------------------------------------
# The module's contract. Everything is typed and validated at the boundary so
# bad input fails at plan time with a readable message instead of mid-apply
# with an AWS API error.
# ---------------------------------------------------------------------------

variable "name" {
  description = "Platform name for this environment, e.g. zenith-prod. The bucket and the reader role are named from it."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,40}[a-z0-9]$", var.name))
    error_message = "name must be lowercase alphanumeric with hyphens; it becomes part of an S3 bucket name."
  }
}

variable "oidc_provider_arn" {
  description = <<-EOT
    ARN of the cluster's IAM OIDC provider. The issuer host and path are
    derived from it, because the ARN already contains them -- taking both as
    inputs only creates a way to pass two values that disagree.
  EOT
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:oidc-provider/", var.oidc_provider_arn))
    error_message = "oidc_provider_arn must be an IAM OIDC provider ARN."
  }
}

variable "service_account" {
  description = "The single Kubernetes service account allowed to assume the reader role."
  type = object({
    namespace = string
    name      = string
  })

  default = {
    namespace = "checkout"
    name      = "checkout"
  }

  validation {
    condition     = length(var.service_account.namespace) > 0 && length(var.service_account.name) > 0
    error_message = "service_account.namespace and service_account.name must both be set."
  }

  validation {
    # Guards against the wildcard trust that BUG 5 describes: a "*" here would
    # make the role assumable by every pod in the cluster.
    condition     = !strcontains(var.service_account.namespace, "*") && !strcontains(var.service_account.name, "*")
    error_message = "service_account must name exactly one namespace and one service account; wildcards are not accepted."
  }
}

variable "kms_key_arn" {
  description = "Customer-managed KMS key for bucket encryption. null falls back to SSE-S3 (AES256)."
  type        = string
  default     = null

  validation {
    condition     = var.kms_key_arn == null || can(regex("^arn:aws[a-z-]*:kms:", coalesce(var.kms_key_arn, "")))
    error_message = "kms_key_arn must be a KMS key ARN or null."
  }
}

variable "read_prefixes" {
  description = <<-EOT
    Key patterns the reader role may read, appended to the bucket ARN as given.

    These are IAM resource patterns, not path prefixes, so a trailing `*` is
    required and its absence is silent: `["merchant/"]` grants GetObject on the
    single exact key `merchant/` and nothing beneath it, which presents as
    AccessDenied on every object while ListBucket still works. Write
    `["merchant/*"]`.

    ["*"] grants the whole bucket.
  EOT
  type        = list(string)
  default     = ["*"]

  validation {
    condition     = length(var.read_prefixes) > 0
    error_message = "read_prefixes must list at least one prefix; use [\"*\"] for the whole bucket."
  }
}

variable "noncurrent_version_retention_days" {
  description = "How long superseded object versions are kept before expiry."
  type        = number
  default     = 30

  validation {
    condition     = var.noncurrent_version_retention_days >= 1 && var.noncurrent_version_retention_days <= 3650
    error_message = "noncurrent_version_retention_days must be between 1 and 3650."
  }
}

variable "access_log_bucket" {
  description = "Bucket that receives S3 server access logs. null disables access logging."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags applied to resources that support them, merged over provider default_tags."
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
