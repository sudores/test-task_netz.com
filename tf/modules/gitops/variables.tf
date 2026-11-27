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

variable "argocd_chart_repository" {
  description = <<-EOT
    Where the argo-cd chart is pulled from.

    An input rather than a literal for one reason: the strongest available fix
    for this dependency is to mirror the chart into a registry this platform
    controls and pull it from there, and that should be a change at the call
    site rather than a change to this module. An `oci://` URL works here as
    well as an HTTPS chart repository.

    README.md states what the pin does and does not cover; this is the one
    component in the platform whose artifact is not content-addressed.
  EOT
  type        = string
  default     = "https://argoproj.github.io/argo-helm"

  validation {
    condition     = can(regex("^(https|oci)://", var.argocd_chart_repository))
    error_message = "argocd_chart_repository must be an https:// or oci:// URL. Plain http would make the one unverified artifact in this platform also an unauthenticated download."
  }
}

variable "argocd_chart_signature" {
  description = <<-EOT
    Helm provenance verification for the argo-cd chart.

    `verify` makes Helm check the chart's `.prov` signature against `keyring`
    before installing, and fail if it is absent or does not match. Both halves
    are required together, which is why they are one object: `verify` with no
    keyring verifies against whatever happens to be in the default keyring on
    the runner, which is a check whose outcome depends on the machine.

    Off by default, and that is a statement about the publisher rather than a
    preference: provenance only works if the chart repository publishes `.prov`
    files, which could not be confirmed from this environment, and turning it on
    against a repository that does not publish them fails every install. Turn it
    on in the same change that establishes where the publisher's key comes from
    and how it gets onto the runner -- a keyring the pipeline fetches at run
    time is not a trust anchor.
  EOT
  type = object({
    verify  = optional(bool, false)
    keyring = optional(string, null)
  })
  default = {}

  validation {
    condition     = !var.argocd_chart_signature.verify || var.argocd_chart_signature.keyring != null
    error_message = "verify = true requires a keyring path: verifying against the runner's default keyring makes the result a property of the machine rather than of the chart."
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

variable "require_signed_revisions" {
  description = <<-EOT
    Assert that this platform enforces commit-signature verification in ArgoCD.

    This flag does not switch enforcement on. Enforcement is the AppProject's
    signatureKeys, which lives in charts/platform and is owned by ArgoCD from
    the first reconcile onwards -- Terraform cannot hold it without fighting
    the self-managed root for it. What this flag does is refuse to apply when
    the two halves of the boundary disagree: enforcement expected, key database
    empty.

    That is the failure this pair of variables exists to prevent, and it is
    worth stating in full because it is not recoverable through the usual
    channel. An AppProject requiring a key the server does not have refuses to
    sync every Application in the project -- including the root Application that
    manages the project. A fix committed to Git therefore cannot reach the
    cluster, and the obvious field resolution is to delete signatureKeys from
    the live object, which silently removes the boundary for good and leaves no
    diff anywhere. Failing a plan is cheap; that is not.

    True by default, so "this platform does not verify signatures" has to be
    typed out at the call site by someone who means it. README.md has the
    bootstrap ordering, and the unbrick path that does not cost the boundary.
  EOT
  type        = bool
  default     = true
}

variable "gpg_public_keys" {
  description = <<-EOT
    Armoured GPG public keys, keyed by key id, loaded into argocd-gpg-keys-cm.

    This is the key database the AppProject's signatureKeys are checked against,
    and -- the part that matters operationally -- it lives in the argo-cd release
    that Terraform owns, not in the self-managed platform chart. So a cluster
    bricked by enforcement without keys is fixable by a terraform apply that
    loads the key, rather than only by deleting the boundary. See
    require_signed_revisions.
  EOT
  type        = map(string)
  default     = {}

  validation {
    condition     = !var.require_signed_revisions || length(var.gpg_public_keys) > 0
    error_message = "require_signed_revisions = true with no gpg_public_keys is the combination that makes a cluster unsyncable through Git. Load the key, or set require_signed_revisions = false deliberately."
  }

  validation {
    # ArgoCD keys this ConfigMap by GPG key id: the 16-hex long id, or a full
    # 40-hex fingerprint. A short id or an email address here produces a key
    # ArgoCD loads and never matches, which looks like enforcement and is not.
    condition = alltrue([
      for id in keys(var.gpg_public_keys) : can(regex("^[0-9A-Fa-f]{16}$|^[0-9A-Fa-f]{40}$", id))
    ])
    error_message = "Each key must be a 16-character GPG long key id or a 40-character fingerprint, matching the ids used in the AppProject's signatureKeys."
  }

  validation {
    condition = alltrue([
      for key in values(var.gpg_public_keys) : can(regex("BEGIN PGP PUBLIC KEY BLOCK", key))
    ])
    error_message = "Each value must be an armoured PGP public key. A binary key, a path, or a private key block would load without error and verify nothing."
  }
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
