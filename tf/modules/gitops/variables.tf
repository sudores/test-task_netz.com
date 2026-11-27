variable "namespace" {
  description = "Namespace ArgoCD runs in."
  type        = string
  default     = "argocd"
}

variable "argocd_chart_version" {
  description = "argo-cd chart version. Pinned exactly, and defaulted here because this module is the only thing that installs it."
  type        = string
  default     = "10.20.0"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.argocd_chart_version))
    error_message = "argocd_chart_version must be an exact x.y.z version. A range here would mean the bootstrap installs a different ArgoCD depending on when it ran."
  }
}

variable "env" {
  description = "Environment name passed into the platform chart."
  type        = string
}

variable "repository" {
  description = "Repository ArgoCD reconciles from, as org/repo. The URL is built from it here, because this module is the only consumer of it."
  type        = string
  default     = "zenith-ai/checkout-platform" # PLACEHOLDER

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$", var.repository))
    error_message = "repository must be in org/repo form."
  }
}

variable "target_revision" {
  description = "Branch, tag or SHA ArgoCD tracks."
  type        = string
  default     = "main"
}

variable "chart_path" {
  description = "Path to the platform chart, relative to this module."
  type        = string
  default     = "../../charts/platform"
}

variable "high_availability" {
  description = "Run ArgoCD's controller, repo server, applicationset controller and Redis with redundancy. Requires at least three schedulable platform nodes."
  type        = bool
  default     = false
}

variable "platform_taint" {
  description = <<-EOT
    The platform node group's taint, in the EKS form the cluster module uses.
    This module derives both the node selector and the matching toleration from
    it, so there is no way to write a toleration that does not match the taint
    it was written for.
  EOT
  type = object({
    key    = string
    value  = string
    effect = string
  })
}

variable "rbac_groups" {
  description = "Identity provider groups mapped to ArgoCD's three roles."
  type = object({
    platform_admins  = string
    release_managers = string
    developers       = string
  })

  default = {
    platform_admins  = "zenith:platform-admins"
    release_managers = "zenith:release-managers"
    developers       = "zenith:developers"
  }
}

variable "enable_local_admin" {
  description = <<-EOT
    Enable ArgoCD's built-in local admin account.

    Default false. The intended access path is OIDC through the company IdP,
    and a shared local admin password in a cluster that can deploy to
    production is a credential nobody rotates. With both this and SSO off, the
    UI has no login at all -- which is survivable, because nothing in the
    delivery path needs the UI, and break-glass is kubectl against the CRDs
    with an audited IAM identity.
  EOT
  type        = bool
  default     = false
}

variable "gpg_public_keys" {
  description = <<-EOT
    Armoured GPG public keys, keyed by key id, loaded into argocd-gpg-keys-cm.
    This is the key database that the AppProject's signatureKeys are checked
    against; without a key here, a project requiring signatures cannot sync
    anything at all.
  EOT
  type        = map(string)
  default     = {}
}

variable "global_values" {
  description = <<-EOT
    Account-specific values merged into the platform chart's `global` block --
    IRSA role ARNs, the registry URL, anything else that differs per account.

    One map rather than a parameter per value, because every one of them has
    the same reason for existing: it is account-specific, so it must reach the
    chart at install time instead of being committed to Git per environment.
    The chart's root Application re-passes them as Helm parameters so they
    survive self-management.
  EOT
  type        = map(string)
  default     = {}
}
