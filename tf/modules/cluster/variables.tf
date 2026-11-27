variable "name" {
  description = "Cluster name."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes minor version, e.g. 1.35. Check the EKS version lifecycle before bumping: leaving standard support multiplies the control-plane rate."
  type        = string

  validation {
    condition     = can(regex("^1\\.(3[0-9]|[4-9][0-9])$", var.kubernetes_version))
    error_message = "kubernetes_version must look like 1.NN."
  }
}

variable "vpc_id" {
  description = "VPC to place the cluster in."
  type        = string
}

variable "subnet_ids" {
  description = "Subnets the data plane runs in."
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "EKS requires subnets in at least two availability zones."
  }
}

variable "control_plane_subnet_ids" {
  description = "Subnets for the control plane's cross-account ENIs. Empty uses subnet_ids, which is the common case; separate them when the control plane belongs in its own subnets."
  type        = list(string)
  default     = []
}

variable "endpoint_public_access" {
  description = <<-EOT
    Expose the Kubernetes API on the internet.

    False by default, and that default is a posture rather than a tightened
    number: with no public endpoint there is nothing on the internet to
    authenticate to. Authentication is IAM-only either way, so this controls
    reachability -- and reachability is exactly what a stolen session, a replay
    of a leaked kubeconfig or a control-plane CVE needs. On this cluster the
    only administrator is the pipeline's own role, which can create
    cluster-admin anywhere, so "reachable but authenticated" is a thin thing to
    be the outer boundary.

    Turning it on is a deliberate act and cannot be a quiet one: the
    validations on public_access_cidrs refuse public access with an empty or
    internet-wide list. What a CI-only platform actually needs reachable, and
    the two ways to keep this false, are in README.md.
  EOT
  type        = bool
  default     = false
}

variable "public_access_cidrs" {
  description = <<-EOT
    CIDRs allowed to reach the public endpoint, if it is enabled at all.

    Empty by default, and empty is only safe because endpoint_public_access is
    false by default. An empty list is NOT "deny everything" at the EKS API:
    publicAccessCidrs is optional there and an absent value means 0.0.0.0/0, so
    an empty allowlist beside an enabled public endpoint fails *open*. That trap
    is why these two variables validate each other instead of each looking
    reasonable alone.

    There is also no honest allowlist to write for this platform. The only
    principal that needs the Kubernetes API is terraform apply, for the two Helm
    releases in modules/gitops -- delivery itself is ArgoCD pulling, from inside
    the cluster. Terraform runs on GitHub-hosted runners
    (docs/decisions/0009-github-hosted-runners.md), which have no stable egress
    range: allowlisting GitHub's published Actions ranges would narrow "the
    internet" to "anyone who can run a workflow on GitHub-hosted infrastructure",
    which is not a boundary. README.md states the residual risk and the paths
    that do not need this list at all.
  EOT
  type        = list(string)
  default     = []

  validation {
    # One regex rather than arithmetic on a split string, because a validation
    # that itself errors on malformed input reports the wrong problem. /16 is
    # the floor on purpose: anything wider is a region of the internet, not an
    # allowlist, and a list that wide should be argued for as public access.
    condition = alltrue([
      for cidr in var.public_access_cidrs :
      can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/(1[6-9]|2[0-9]|3[0-2])$", cidr))
    ])
    error_message = "Each entry must be an IPv4 CIDR between /16 and /32. EKS accepts no IPv6 here, and 0.0.0.0/0 is not an allowlist."
  }

  validation {
    condition     = !var.endpoint_public_access || length(var.public_access_cidrs) > 0
    error_message = "endpoint_public_access = true with no public_access_cidrs is the fail-open case: EKS reads an absent list as 0.0.0.0/0. Supply the ranges, or leave the public endpoint off."
  }
}

variable "enable_regional_ebs_encryption_default" {
  description = <<-EOT
    Require EBS encryption by default for every volume created in this account
    and region.

    On by default, because it is the one control this module has over EKS Auto
    Mode node volumes: those nodes launch from launch templates AWS owns, where
    there is no `encrypted = true` to set. The managed node group declares its
    own encryption explicitly and does not depend on this.

    It is deliberately a wide setting, and it is wide in the safe direction --
    the failure mode of "something in this account created an unencrypted
    volume" is worse than the failure mode of "something in this account got
    encryption it did not ask for". Turn it off only if the account already
    manages this setting somewhere else, because two owners of one regional
    toggle is drift with a 24-hour feedback loop.
  EOT
  type        = bool
  default     = true
}

variable "auto_mode_node_pools" {
  description = <<-EOT
    EKS Auto Mode node pools to enable. Auto Mode is AWS-operated Karpenter:
    the same NodePool CRDs, with the controller, the node AMIs and the node IAM
    surface owned by AWS instead of by us.
  EOT
  type        = list(string)
  default     = ["system", "general-purpose"]

  validation {
    condition     = alltrue([for p in var.auto_mode_node_pools : contains(["system", "general-purpose"], p)])
    error_message = "auto_mode_node_pools accepts only the built-in pools: system, general-purpose."
  }
}

variable "node_groups" {
  description = <<-EOT
    Managed node groups, by name. A map rather than a single group, because the
    day a second one is needed (arm64, a GPU pool, a pool for a noisy tenant) it
    should be an entry here and not a change to this module.

    Everything except size has a default, so a caller declares what is specific
    to its environment and nothing else. The defaults are the opinionated part:
    Bottlerocket, encrypted gp3, IMDSv2 with one hop, SSM for access, and node
    auto-repair on.
  EOT
  type = map(object({
    instance_types = list(string)
    min_size       = number
    max_size       = number
    desired_size   = number

    disk_size     = optional(number, 50)
    capacity_type = optional(string, "ON_DEMAND")

    # Bottlerocket: no shell on the host, no package manager, read-only root
    # filesystem, and a separate data volume. There is less of it to patch and
    # much less of it to misuse from a compromised container.
    ami_type = optional(string, "BOTTLEROCKET_x86_64")

    labels = optional(map(string), {})

    taints = optional(map(object({
      key    = string
      value  = string
      effect = string
    })), {})

    # Per-group, because a GPU pool or a pool that talks to a specific service
    # needs different policies than the platform pool does.
    iam_role_additional_policies = optional(map(string), {
      ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
    })

    max_unavailable_percentage = optional(number, 33)
  }))

  validation {
    condition     = alltrue([for g in var.node_groups : g.min_size <= g.desired_size && g.desired_size <= g.max_size])
    error_message = "Every node group must satisfy min_size <= desired_size <= max_size."
  }

  validation {
    condition     = alltrue([for g in var.node_groups : contains(["ON_DEMAND", "SPOT"], g.capacity_type)])
    error_message = "capacity_type must be ON_DEMAND or SPOT."
  }

  validation {
    condition     = alltrue([for g in var.node_groups : alltrue([for t in g.taints : contains(["NO_SCHEDULE", "NO_EXECUTE", "PREFER_NO_SCHEDULE"], t.effect)])])
    error_message = "Taint effects must be NO_SCHEDULE, NO_EXECUTE or PREFER_NO_SCHEDULE (the EKS spelling)."
  }
}

variable "log_types" {
  description = "Control-plane log types to ship to CloudWatch. These three answer who called the API and what the authenticator decided; the rest are noisy enough to sample instead."
  type        = list(string)
  default     = ["api", "audit", "authenticator"]
}

variable "log_retention_days" {
  description = "Retention for the control-plane log group."
  type        = number
  default     = 90
}

variable "admin_principal_arns" {
  description = <<-EOT
    IAM principals granted cluster-admin through an EKS access entry. The
    deploying role must be listed: this module turns off the upstream
    creator-admin shortcut, so whoever happens to run apply does not silently
    become a cluster administrator.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.admin_principal_arns) > 0
    error_message = "At least one admin principal is required, or nothing -- including Terraform's own Helm releases -- can reach the API."
  }
}

variable "deletion_protection" {
  description = "Refuse to delete the cluster until this is turned off."
  type        = bool
  default     = true
}

variable "tags" {
  description = "Extra tags, merged over the provider's default_tags."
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
