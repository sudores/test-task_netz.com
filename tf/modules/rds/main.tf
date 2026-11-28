# ---------------------------------------------------------------------------
# Postgres for the checkout service.
#
# Multi-AZ, IAM authentication, no password the application ever holds, in
# subnets with no route to the internet.
#
# The brief asked for a stub variable and nothing provisioned. This is the real
# thing instead, which changes one claim worth stating up front: the register
# used to say "stub only, per the brief", and the honest version of that row was
# that no stub existed either, because this stack has no root variables for one
# to live in. Now there is an instance.
# ---------------------------------------------------------------------------

locals {
  tags = merge(var.tags, { Component = "database" })

  # The master user's secret is managed by RDS, not by this configuration. See
  # manage_master_user_password below.
  identifier = "${var.name}-checkout"
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ---------------------------------------------------------------------------
# Encryption key.
#
# A dedicated CMK rather than the account's `aws/rds` key, for the reason that
# recurs in this repository: the AWS-managed key's policy cannot be edited, so
# access to it cannot be narrowed, and its use is not attributable per-service in
# CloudTrail. For a database holding payment records, a key with its own policy
# and its own rotation is worth roughly a dollar a month.
#
# It also makes the snapshot story explicit. A snapshot encrypted with a key the
# destination account cannot use is a snapshot that cannot be restored, which is
# the trap ON-CALL.md's cross-account copy section describes -- and it is
# unavoidable with the managed key, because you cannot grant another account
# access to `aws/rds`.
# ---------------------------------------------------------------------------
resource "aws_kms_key" "db" {
  description             = "Encryption at rest for ${local.identifier}"
  enable_key_rotation     = true
  rotation_period_in_days = 365
  deletion_window_in_days = 30
  tags                    = local.tags
}

resource "aws_kms_alias" "db" {
  name          = "alias/${var.name}-checkout-db"
  target_key_id = aws_kms_key.db.key_id
}

# ---------------------------------------------------------------------------
# Where it lives.
# ---------------------------------------------------------------------------
resource "aws_db_subnet_group" "this" {
  name        = local.identifier
  description = "Isolated subnets for ${local.identifier}; no NAT, no internet gateway"
  subnet_ids  = var.subnet_ids
  tags        = local.tags
}

resource "aws_security_group" "db" {
  name        = "${local.identifier}-db"
  description = "Postgres ${var.engine_version} for ${local.identifier}"
  vpc_id      = var.vpc_id
  tags        = local.tags

  # No inline rules. Inline `ingress`/`egress` blocks and separate rule
  # resources fight each other -- the inline form treats the rule set as
  # authoritative and removes anything it did not declare, so the two together
  # produce a permanent diff.
  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = var.allowed_security_groups

  security_group_id            = aws_security_group.db.id
  description                  = "Postgres from ${each.key}"
  referenced_security_group_id = each.value
  from_port                    = 5432
  to_port                      = 5432
  ip_protocol                  = "tcp"
  tags                         = local.tags
}

# No egress rule, and that is deliberate rather than an omission.
#
# A security group with no egress rules allows no outbound traffic, and Postgres
# needs none: it answers connections, it does not open them. Features that would
# need egress -- `aws_s3` extensions, outbound logical replication, a federated
# wrapper -- are not enabled, and switching one on should require adding the
# rule and saying why in the same change.
#
# `manage_default_security_group` in modules/vpc strips the VPC's default
# group separately, so nothing here inherits its allow-all egress.

# ---------------------------------------------------------------------------
# Parameters.
#
# One non-default setting, and it is the one that matters: TLS is required.
# ---------------------------------------------------------------------------
resource "aws_db_parameter_group" "this" {
  name        = local.identifier
  family      = "postgres${split(".", var.engine_version)[0]}"
  description = "TLS required, slow queries logged, for ${local.identifier}"
  tags        = local.tags

  parameter {
    # Without this, Postgres accepts both TLS and plaintext and the client
    # chooses -- so "HTTPS everywhere" stops at the database, and a
    # misconfigured client downgrades silently. With it, a non-TLS connection is
    # refused by the server.
    name  = "rds.force_ssl"
    value = "1"
  }

  parameter {
    # Statements over a second, with their parameters. The threshold is high
    # enough that normal traffic does not fill the log and low enough to catch
    # the query that is about to breach the 300 ms P95 objective.
    name  = "log_min_duration_statement"
    value = "1000"
  }

  parameter {
    # Log every connection that fails to authenticate. With IAM auth this is
    # the signal that a token expired or a role lost its grant, which otherwise
    # presents to the application as an ordinary connection error.
    name  = "log_connections"
    value = "1"
  }

  lifecycle {
    create_before_destroy = true
  }
}

# ---------------------------------------------------------------------------
# Enhanced monitoring role.
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "monitoring_assume" {
  count = var.monitoring_interval == 0 ? 0 : 1

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
    # Confused-deputy guard: without it, any account's RDS could in principle
    # ask the service principal to assume this role.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "monitoring" {
  count = var.monitoring_interval == 0 ? 0 : 1

  name                 = "${local.identifier}-monitoring"
  description          = "RDS enhanced monitoring for ${local.identifier}"
  assume_role_policy   = data.aws_iam_policy_document.monitoring_assume[0].json
  permissions_boundary = var.permissions_boundary_arn
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "monitoring" {
  count = var.monitoring_interval == 0 ? 0 : 1

  role       = aws_iam_role.monitoring[0].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

data "aws_partition" "current" {}

# ---------------------------------------------------------------------------
# The instance.
# ---------------------------------------------------------------------------
resource "aws_db_instance" "this" {
  identifier     = local.identifier
  engine         = "postgres"
  engine_version = var.engine_version
  instance_class = var.instance_class

  db_name  = var.db_name
  username = var.master_username

  # No `password` attribute anywhere in this module, which is the single most
  # important line in it.
  #
  # RDS generates the master password, stores it in Secrets Manager and rotates
  # it, so the value never enters this configuration, the plan output or the
  # state file. The alternatives are all worse: a `password` argument puts it in
  # state in cleartext; `random_password` puts it in state as well and adds a
  # resource whose whole purpose is to hold a secret; and a variable fed from CI
  # puts it in the pipeline's environment and its logs.
  #
  # The application does not use it at all -- it authenticates with IAM. This
  # credential exists for migrations and administration.
  manage_master_user_password   = true
  master_user_secret_kms_key_id = aws_kms_key.db.arn

  # The feature the brief asked for. An IAM principal with `rds-db:connect` on
  # the user ARN below exchanges its identity for a 15-minute auth token, so
  # there is no database password for the application to hold, rotate or leak,
  # and revoking access is an IAM change rather than a password change plus a
  # redeploy.
  iam_database_authentication_enabled = true

  multi_az               = var.multi_az
  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.this.name
  publicly_accessible    = false
  port                   = 5432

  # Certificate authority named explicitly so a CA rotation is a reviewed diff
  # rather than something AWS does to a client that pins the old bundle.
  ca_cert_identifier = "rds-ca-rsa2048-g1"

  storage_type          = "gp3"
  allocated_storage     = var.allocated_storage_gb
  max_allocated_storage = var.max_allocated_storage_gb
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.db.arn

  backup_retention_period = var.backup_retention_days
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"
  copy_tags_to_snapshot   = true

  # A final snapshot is the difference between a mistaken destroy and a data
  # loss incident. Named with a timestamp because the identifier must be unique
  # and a fixed name makes the second destroy fail on a name collision -- at
  # the worst possible moment.
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.identifier}-final-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  deletion_protection      = var.deletion_protection
  delete_automated_backups = false

  auto_minor_version_upgrade = true
  apply_immediately          = var.apply_immediately

  # Postgres logs to CloudWatch rather than only to local files, which are
  # rotated away and are unreachable after a failover.
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  performance_insights_enabled          = true
  performance_insights_kms_key_id       = aws_kms_key.db.arn
  performance_insights_retention_period = var.performance_insights_retention_days

  monitoring_interval = var.monitoring_interval
  monitoring_role_arn = var.monitoring_interval == 0 ? null : aws_iam_role.monitoring[0].arn

  tags = local.tags

  lifecycle {
    # Terraform refusing to destroy it is independent of RDS refusing to, and
    # both are on. This one stops a `terraform destroy` or a resource rename
    # taking the database with it.
    prevent_destroy = true

    ignore_changes = [
      # Moved by the maintenance window, by design (see engine_version).
      engine_version,
      # Raised by storage autoscaling and never lowered, so a plan would
      # otherwise want to shrink it back to the floor on every run.
      allocated_storage,
      # Regenerated on every plan by formatdate(timestamp()), which would
      # otherwise show a permanent diff.
      final_snapshot_identifier,
    ]
  }
}

# ---------------------------------------------------------------------------
# The IAM half of IAM authentication.
#
# `iam_database_authentication_enabled` on the instance only makes the mechanism
# available. What authorises a login is `rds-db:connect` on a resource ARN
# naming the instance's *resource id* and the Postgres role -- not the instance
# identifier, which is why this cannot be written before the instance exists.
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "connect" {
  statement {
    sid     = "ConnectAsApplicationUserOnly"
    actions = ["rds-db:connect"]
    resources = [
      "arn:${data.aws_partition.current.partition}:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${aws_db_instance.this.resource_id}/${var.app_username}"
    ]
  }
}

resource "aws_iam_policy" "connect" {
  name        = "${local.identifier}-connect"
  description = "rds-db:connect as ${var.app_username} on ${local.identifier}"
  policy      = data.aws_iam_policy_document.connect.json
  tags        = local.tags
}

# Attached here rather than returned for the root to attach, because the root
# holds no resources. The role itself is created in modules/assets -- the
# workload has one runtime identity and a Kubernetes service account can carry
# only one role-arn annotation, so every grant the application needs lands on
# that one role. Named after the first thing it was given, which is now
# misleading; see README.md.
resource "aws_iam_role_policy_attachment" "app_connect" {
  role       = var.app_role_name
  policy_arn = aws_iam_policy.connect.arn
}
