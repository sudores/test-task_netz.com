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
  description = <<-EOT
    How many build-tagged images to retain -- the ones the pipeline pushes per
    commit, not the released ones. Releases are retained separately by
    keep_release_images, because a count that mixes the two expires a release
    whenever enough commits land after it.
  EOT
  type        = number
  default     = 50

  validation {
    condition     = var.keep_last_images >= 10
    error_message = "Keep at least 10 images: rollback targets have to outlive a bad week, not a bad hour."
  }
}

variable "keep_release_images" {
  description = <<-EOT
    How many release-tagged images to retain.

    A ceiling against unbounded growth, not a retention target: releases are the
    one thing in this registry that must still exist when somebody needs to roll
    back to a version rather than to a commit, and they arrive at release
    cadence rather than at commit cadence. The default is high enough that the
    rule effectively never fires for this service, which is the intended
    behaviour -- the rule exists because an ECR lifecycle policy protects an
    image by *claiming* it at a higher priority, so a release rule that did not
    exist would hand release images to the build rule.
  EOT
  type        = number
  default     = 500

  validation {
    condition     = var.keep_release_images >= 50
    error_message = "Keep at least 50 release images: this is a ceiling against unbounded growth, and a low one turns it into a deletion policy for old versions."
  }
}

variable "release_tag_prefix" {
  description = <<-EOT
    Tag prefix that marks a released image. "v", matching the v*.*.* tags
    ci.yml adds to an already-promoted digest.

    One prefix, not a list, and that is a property of ECR rather than a
    simplification: tagPrefixList selects images carrying a tag matching every
    prefix in it, so a list means AND and would quietly match almost nothing.
  EOT
  type        = string
  default     = "v"

  validation {
    condition     = length(var.release_tag_prefix) > 0 && var.release_tag_prefix != var.build_tag_prefix
    error_message = "release_tag_prefix must be non-empty and different from build_tag_prefix, or the two retention rules select the same images."
  }
}

variable "build_tag_prefix" {
  description = <<-EOT
    Tag prefix the pipeline pushes per commit. "sha-", matching the
    sha-<commit> tag deploy.yml pushes.

    Deliberately not a prefix of the cosign artifact tags (sha256-<digest>.sig):
    "sha-" does not match "sha256-", so signatures are not counted or expired by
    the build rule.
  EOT
  type        = string
  default     = "sha-"

  validation {
    condition     = length(var.build_tag_prefix) > 0
    error_message = "build_tag_prefix must be non-empty: an empty prefix selects every tagged image, which is the rule this policy was written to remove."
  }
}

variable "untagged_expiry_days" {
  description = <<-EOT
    Expire untagged images after this many days.

    Safe for this pipeline because every pushed image is tagged sha-<commit>, so
    an untagged manifest here is a dangling one. It would stop being safe if the
    build ever became multi-architecture: the child manifests of an image index
    are untagged, and ECR will expire them out from under the index. The build
    is single-platform (linux/amd64, attestations off) in
    .github/actions/build-image, which is what makes this rule harmless today.
  EOT
  type        = number
  default     = 7

  validation {
    condition     = var.untagged_expiry_days >= 1
    error_message = "untagged_expiry_days must be at least 1: expiring same-day would race the pipeline's own push-then-tag sequence."
  }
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
