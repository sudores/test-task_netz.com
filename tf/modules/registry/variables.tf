variable "name" {
  description = <<-EOT
    Registry namespace. Deliberately NOT the per-environment name: the
    repository path has to be identical in both accounts, or an image reference
    changes when it is promoted and a digest-pinned promotion stops meaning
    anything.
  EOT
  type        = string
}

variable "app_name" {
  description = "Service this repository holds. The repository is <name>/<app_name>."
  type        = string
  default     = "checkout"
}

variable "immutable_tags" {
  description = <<-EOT
    Refuse to overwrite an existing tag. Promotion in this platform is by
    digest, so mutable tags buy nothing and cost the ability to answer "what was
    actually running when this broke".
  EOT
  type        = bool
  default     = true
}

variable "kms_key_arn" {
  description = "Customer-managed key for repository encryption. null uses AES256."
  type        = string
  default     = null
}

variable "keep_last_images" {
  description = "How many tagged images to retain."
  type        = number
  default     = 50

  validation {
    condition     = var.keep_last_images >= 10
    error_message = "Keep at least 10 images: rollback targets have to outlive a bad week, not a bad hour."
  }
}

variable "untagged_expiry_days" {
  description = "Expire untagged images after this many days."
  type        = number
  default     = 7
}

variable "enable_enhanced_scanning" {
  description = <<-EOT
    Turn on Inspector-backed enhanced scanning. NOTE: this is a registry-wide
    (per account, per region) setting, not a per-repository one -- it is
    declared here because each environment has its own registry in its own
    account, so there is exactly one caller per registry.
  EOT
  type        = bool
  default     = true
}

variable "allow_pull_principal_arns" {
  description = <<-EOT
    Principals outside this account allowed to pull. Expected to stay empty:
    each environment has its own registry in its own account precisely so that
    no cross-account grant is needed. CI pushes the same build to each registry
    instead, and the digest is identical because image digests are
    content-addressed.
  EOT
  type        = list(string)
  default     = []
}

variable "tags" {
  description = "Tags applied to resources that support them."
  type        = map(string)
  default     = {}
}
