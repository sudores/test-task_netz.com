variable "name" {
  description = "Platform name for this environment, e.g. zenith-main. The instance, its subnet group and its key are named from it."
  type        = string
}

variable "vpc_id" {
  description = "VPC the instance lives in."
  type        = string
}

variable "subnet_ids" {
  description = <<-EOT
    Subnets for the DB subnet group. These must be the network module's
    *isolated* subnets -- no NAT gateway, no internet gateway, no route off the
    VPC at all.

    Not the private subnets, and the difference is the whole point: a private
    subnet can still open outbound connections, which is a weaker guarantee than
    "cannot reach the internet even by accident". A database has no business
    making outbound connections, so it gets the tier that cannot.

    At least two availability zones, because Multi-AZ needs somewhere to put the
    standby. Validated below rather than discovered at apply.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.subnet_ids) >= 2
    error_message = "A DB subnet group needs subnets in at least two availability zones; Multi-AZ cannot place a standby otherwise."
  }
}

variable "allowed_security_groups" {
  description = <<-EOT
    Security groups permitted to reach Postgres on 5432, as a map of label to
    group id. In practice one entry, the cluster's node security group.

    Security-group references rather than CIDRs on purpose: a CIDR allows
    anything that happens to hold an address in that range, including a future
    workload nobody intended, while a group reference follows the identity of
    the thing allowed. It also survives the node CIDRs changing.

    A **map**, not a list, and the reason is not style. The rule resource is
    `for_each`-ed over this, and `for_each` requires keys to be known at plan
    time. A list of group ids produces keys derived from the ids themselves, and
    those ids do not exist until the cluster is applied -- so a list fails with
    "Invalid for_each argument: the given key depends on resource attributes
    that cannot be determined until apply". A map keyed by a label the caller
    writes has keys known at plan time and values that may be unknown, which is
    exactly the shape this needs.

    `count` would also work and is worse: it addresses rules by position, so
    inserting an entry renumbers every rule after it and Terraform destroys and
    recreates them. On a database's ingress rules that is a brief outage for a
    cosmetic edit.
  EOT
  type        = map(string)

  validation {
    condition     = length(var.allowed_security_groups) > 0
    error_message = "At least one source security group is required; an instance nothing can reach is not a deployment, it is a bill."
  }
}

variable "app_role_name" {
  description = <<-EOT
    Name of the workload's IRSA role, which this module grants `rds-db:connect`
    to.

    The grant lives here rather than with the role because its resource ARN
    contains the instance's `dbi-resource-id`, which does not exist until the
    instance does. Writing it anywhere else means either hardcoding a resource
    id or a second apply.
  EOT
  type        = string
}

variable "db_name" {
  description = "Initial database name."
  type        = string
  default     = "checkout"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.db_name))
    error_message = "db_name must start with a lowercase letter and contain only lowercase letters, digits and underscores."
  }
}

variable "master_username" {
  description = <<-EOT
    The master user. Used for schema migrations and administration, never by the
    application -- the application authenticates with IAM and has no password at
    all.

    `rds` and `admin` are reserved by RDS and rejected at apply; refused here so
    the failure names the variable.
  EOT
  type        = string
  default     = "checkout_admin"

  validation {
    condition     = !contains(["rds", "admin", "rdsadmin", "postgres"], lower(var.master_username))
    error_message = "master_username must not be rds, rdsadmin, admin or postgres; RDS reserves those."
  }
}

variable "app_username" {
  description = <<-EOT
    The Postgres role the application authenticates as over IAM.

    **This module cannot create it.** A Postgres role is created with SQL, which
    needs a connection to a running instance, which Terraform does not have and
    should not have. Until somebody runs

      CREATE USER checkout; GRANT rds_iam TO checkout;

    the `rds-db:connect` grant below authorises a login for a role that does not
    exist. That is recorded in README.md rather than left to be discovered.
  EOT
  type        = string
  default     = "checkout"

  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,62}$", var.app_username))
    error_message = "app_username must start with a lowercase letter and contain only lowercase letters, digits and underscores."
  }
}

variable "engine_version" {
  description = <<-EOT
    Postgres major.minor.

    Pinned exactly, with `auto_minor_version_upgrade` on, which looks
    contradictory and is not: the pin is what the instance is created at and
    what a plan compares against, and AWS moves the minor version inside a
    maintenance window for patches. A range here would make `plan` noisy on
    every patch release; `null` would let AWS pick the default major, which is
    the version that changes under you.
  EOT
  type        = string
  default     = "17.12"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+$", var.engine_version))
    error_message = "engine_version must be major.minor, e.g. 17.12."
  }
}

variable "instance_class" {
  description = "Instance class. db.r6g.large in production, db.t4g.medium in staging."
  type        = string

  validation {
    condition     = can(regex("^db\\.[a-z0-9]+\\.[a-z0-9]+$", var.instance_class))
    error_message = "instance_class must look like db.<family>.<size>."
  }
}

variable "multi_az" {
  description = <<-EOT
    Multi-AZ deployment: a synchronous standby in a second availability zone,
    with automatic failover.

    Worth being precise about what this is not, because the name invites the
    wrong assumption and it is the most common misreading of RDS. The standby is
    **not readable**. It serves no queries, it does not reduce load on the
    primary, and it is not a read replica -- it exists so that losing an AZ costs
    a failover rather than a restore. Read scaling is a separate
    `aws_db_instance` with `replicate_source_db`, which this module does not
    create; see README.md.
  EOT
  type        = bool
}

variable "backup_retention_days" {
  description = <<-EOT
    Automated backup retention, which is also the point-in-time-recovery window.

    This is the number that matters, not the daily snapshot: PITR replays
    transaction logs to roughly five-minute granularity, where a daily snapshot
    alone has an RPO of up to 24 hours. ON-CALL.md works through the restore.
  EOT
  type        = number

  validation {
    condition     = var.backup_retention_days >= 1 && var.backup_retention_days <= 35
    error_message = "backup_retention_days must be between 1 and 35. Zero disables automated backups and point-in-time recovery entirely."
  }
}

variable "deletion_protection" {
  description = <<-EOT
    Refuse `DeleteDBInstance` at the API.

    Independent of Terraform's `prevent_destroy`, and both are set: lifecycle
    blocks stop *this* configuration destroying the instance, while deletion
    protection stops anything else -- a console click, a script, a different
    Terraform state that adopted it.
  EOT
  type        = bool
  default     = true
}

variable "permissions_boundary_arn" {
  description = "Permissions boundary carried by every role this module creates. Required, not optional -- a boundary that can be omitted is not a boundary."
  type        = string

  validation {
    condition     = can(regex("^arn:aws[a-z-]*:iam::[0-9]{12}:policy/", var.permissions_boundary_arn))
    error_message = "permissions_boundary_arn must be an IAM policy ARN."
  }
}

variable "monitoring_interval" {
  description = "Enhanced monitoring granularity in seconds; 0 disables it. 60 is the useful default -- CloudWatch's standard metrics miss per-process and per-filesystem detail."
  type        = number
  default     = 60

  validation {
    condition     = contains([0, 1, 5, 10, 15, 30, 60], var.monitoring_interval)
    error_message = "monitoring_interval must be one of 0, 1, 5, 10, 15, 30, 60."
  }
}

variable "performance_insights_retention_days" {
  description = "Performance Insights retention. 7 is the free tier; anything else is billed per vCPU per month."
  type        = number
  default     = 7

  validation {
    condition     = var.performance_insights_retention_days == 7 || var.performance_insights_retention_days == 731 || (var.performance_insights_retention_days % 31 == 0 && var.performance_insights_retention_days <= 713)
    error_message = "performance_insights_retention_days must be 7, 731, or a multiple of 31 up to 713."
  }
}

variable "allocated_storage_gb" {
  description = "Initial gp3 storage. Autoscaling raises it up to max_allocated_storage_gb; it never shrinks, which is why the floor is small."
  type        = number
  default     = 50
}

variable "max_allocated_storage_gb" {
  description = <<-EOT
    Storage autoscaling ceiling. Must exceed allocated_storage_gb or RDS rejects
    it.

    A ceiling rather than unlimited growth, because the failure mode of
    unlimited is a runaway query filling a disk at $0.12/GiB-month until
    somebody reads a bill. The budget alarm in modules/guardrails is the other
    half of that.
  EOT
  type        = number
  default     = 500
}

variable "apply_immediately" {
  description = "Apply changes outside the maintenance window. False in production: a parameter change that forces a reboot should happen when somebody chose, not when a pipeline merged."
  type        = bool
  default     = false
}

variable "tags" {
  description = "Tags merged into everything this module creates."
  type        = map(string)
  default     = {}
}
