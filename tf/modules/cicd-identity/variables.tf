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

    A list per role, not a single path, because job_workflow_ref names the file
    that *defines the job*, not the one the run started from. A job inside a
    reusable workflow presents the reusable workflow's path, so a role used both
    directly and through `uses:` has to trust both files. The deploy role is
    exactly that case: deploy.yml publishes images, and ci.yml re-tags an
    already-published digest when a release tag is pushed.

    Keyed by role so a third role is an entry here rather than a change to the
    resources below.
  EOT
  type        = map(list(string))

  default = {
    terraform = [".github/workflows/terraform.yml"]

    deploy = [
      ".github/workflows/deploy.yml", # per-environment publish, called by ci.yml
      ".github/workflows/ci.yml",     # release tags, which only re-tag a digest
    ]
  }

  validation {
    condition     = alltrue([for path in flatten(values(var.workflows)) : startswith(path, ".github/workflows/")])
    error_message = "Workflow paths must start with .github/workflows/."
  }

  validation {
    condition     = alltrue([for paths in values(var.workflows) : length(paths) > 0])
    error_message = "Every role must trust at least one workflow file; an empty list would trust none and the role would be unusable."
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

    It also does not fix the hazard it looks like it fixes. A SHA pin on a file
    that does not exist cannot be written, because there is no commit to name --
    so the pre-authorised-slot problem is not solved by defaulting this to some
    value; it is solved by refusing to trust a path that is not in the tree,
    which is what the preconditions in main.tf do. What a SHA pin buys is
    protection against a *merged* change to an existing trusted workflow, and
    the price is that every such change needs a break-glass apply. That is the
    right trade once the platform has an on-call rotation to do the rotation;
    it is the wrong one while a single pipeline is the only way to apply.

    Until then the boundary is: repository + environment + exact workflow path +
    GitHub-hosted runner, with the file's existence asserted at plan time.
  EOT
  type        = string
  default     = null

  validation {
    condition     = var.pinned_workflow_sha == null || can(regex("^[0-9a-f]{40}$", coalesce(var.pinned_workflow_sha, "")))
    error_message = "pinned_workflow_sha must be a full 40-character commit SHA, or null."
  }
}

variable "require_github_hosted_runner" {
  description = <<-EOT
    Require the runner_environment claim to be github-hosted, so a self-hosted
    runner cannot mint these roles' credentials.

    Default true because this platform runs no self-hosted runners: the claim
    costs nothing to pin and closes a path that leaves no trace in Git -- the
    token is readable on the runner's own filesystem, so whoever can register a
    runner for this repository gets the role without changing any code. Set it
    false only together with a written reason for why a self-hosted runner is
    allowed to hold production credentials.
  EOT
  type        = bool
  default     = true
}

variable "repository_root" {
  description = <<-EOT
    Directory to resolve trusted workflow paths against when asserting, at plan
    time, that every file a trust policy names is actually in this commit.

    Defaults to the parent of the root module, which is the repository root for
    every way this stack is applied (CI uses `terraform -chdir=tf`). It exists
    as an input only so the assertion can be pointed at the right tree rather
    than deleted when a layout changes.
  EOT
  type        = string
  default     = null
}

variable "registry_arn" {
  description = "ECR repository the deploy role may push to."
  type        = string
}

variable "deploy_toggle_parameter_arn" {
  description = "SSM parameter the deploy role reads to discover whether deploys are paused."
  type        = string
}

variable "tags" {
  description = "Tags applied to resources that support them."
  type        = map(string)
  default     = {}
}
