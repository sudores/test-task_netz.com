variable "name" {
  description = "Platform name for this environment, e.g. zenith-prod. Role names are derived from it."
  type        = string
}

variable "env" {
  description = "GitHub Environment these roles are bound to. The sub claim is pinned to it, so a job without `environment:` cannot assume them."
  type        = string
}

variable "repository" {
  description = <<-EOT
    The repository the OIDC trust is scoped to, as org/repo. Defaulted here
    because it is this module's business: these roles exist to be assumed by
    this repository's workflows and by nothing else.
  EOT
  type        = string
  default     = "zenith-ai/checkout-platform" # PLACEHOLDER

  validation {
    condition     = can(regex("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$", var.repository))
    error_message = "repository must be in org/repo form."
  }
}

variable "default_branch" {
  description = "Branch the trusted workflow refs are pinned to."
  type        = string
  default     = "main"
}

variable "workflows" {
  description = <<-EOT
    Workflow files, by role, that each role trusts. The job_workflow_ref claim
    is pinned to these exact paths at the default branch, so a workflow added on
    a side branch cannot assume them even with the right environment.

    Keyed by role so a third role is an entry here rather than a change to the
    resources below.
  EOT
  type        = map(string)

  default = {
    terraform = ".github/workflows/terraform.yml"
    deploy    = ".github/workflows/ci.yml"
  }

  validation {
    condition     = alltrue([for path in var.workflows : startswith(path, ".github/workflows/")])
    error_message = "Workflow paths must start with .github/workflows/."
  }

  validation {
    condition     = alltrue([for role in ["terraform", "deploy"] : contains(keys(var.workflows), role)])
    error_message = "workflows must define at least the terraform and deploy roles."
  }
}

variable "pinned_workflow_sha" {
  description = <<-EOT
    When set, trust additionally requires job_workflow_sha to equal this commit
    -- the strongest pin GitHub's OIDC claims allow, because it names the exact
    bytes of the workflow file that may assume the role.

    It is null by default, and that is a deliberate, documented choice rather
    than laziness: pinning the SHA means every change to a workflow file must be
    merged first and then applied to IAM, and the role that applies IAM is
    itself pinned, so the pipeline cannot update its own pin. Enabling it
    requires the two-phase rotation in SECURITY.md and a break-glass path.
    Until then, the ref + environment + repo conditions are the boundary.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.pinned_workflow_sha == null || can(regex("^[0-9a-f]{40}$", coalesce(var.pinned_workflow_sha, "")))
    error_message = "pinned_workflow_sha must be a full 40-character commit SHA, or null."
  }
}

variable "registry_arn" {
  description = "ECR repository the deploy role may push to."
  type        = string
}

variable "deploy_toggle_parameter_arn" {
  description = "SSM parameter the deploy role reads to discover whether deploys are paused."
  type        = string
}

variable "state_account_id" {
  description = <<-EOT
    Account holding Terraform state. The role to assume there follows
    modules/tfstate's naming, so it is derived rather than passed: two copies of
    the same ARN are two things that can disagree.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.state_account_id))
    error_message = "state_account_id must be a 12-digit AWS account id."
  }
}

variable "tags" {
  description = "Tags applied to resources that support them."
  type        = map(string)
  default     = {}
}
