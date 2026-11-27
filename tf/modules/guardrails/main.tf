# ---------------------------------------------------------------------------
# Account guardrails: the environment tripwire, the cost brake, and the
# account's log bucket.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  # Derived, not passed: a caller that composes this name is a caller that can
  # compose a different one next time. Region is in it because bucket names are
  # global and this platform may well run in two.
  log_bucket_name = "${var.name}-logs-${data.aws_region.current.region}"

  tags = merge(var.tags, { Component = "guardrails" })
}

# ---------------------------------------------------------------------------
# Environment tripwire
# ---------------------------------------------------------------------------

# The second half of the identity interlock described in tf/main.tf.
#
# IAM already prevents reading another environment's state (the state role's
# trust policy and key-prefix scoping). This covers the remaining case: state
# that was written as one environment being planned as another -- a restored
# backup, a hand-edited backend file, a copied state object.
#
# triggers_replace means a changed environment demands replacement;
# prevent_destroy makes that replacement a hard error. The plan stops before
# anything is touched, with the mismatch named.
#
# This resource lives in a module rather than the root because the root holds no
# resources at all, and that invariant is worth more than the convenience of
# putting it next to the derivation it protects.
resource "terraform_data" "env_lock" {
  input            = var.env
  triggers_replace = var.env

  lifecycle {
    prevent_destroy = true
  }
}

# ---------------------------------------------------------------------------
# Cost brake
# ---------------------------------------------------------------------------

# The key both alert topics are encrypted with -- this one and the security
# topic in modules/detection.
#
# It exists because `alias/aws/sns` does not work for this, in a way that fails
# silently and therefore deserves the dollar a month it costs to avoid. Server-
# side encryption on an SNS topic requires the *publisher* to hold
# kms:GenerateDataKey* and kms:Decrypt on the key. For an AWS service publisher
# -- Budgets here, EventBridge in modules/detection -- that permission can only
# come from the key policy, and the policy of an AWS managed key cannot be
# edited. So a topic encrypted with alias/aws/sns accepts publishes from IAM
# principals and rejects them from services: the cost brake's notifications
# never arrive, nothing errors during apply, and the topic looks encrypted and
# correctly configured in the console.
#
# A customer-managed key in this module rather than one per topic because a key
# is priced per key, the two topics have the same threat model, and the
# alternative is paying twice to encrypt the same class of message.
resource "aws_kms_key" "alerts" {
  description             = "Encryption for this account's alert topics"
  enable_key_rotation     = true
  rotation_period_in_days = 365
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.alerts_key.json
  tags                    = local.tags
}

resource "aws_kms_alias" "alerts" {
  name          = "alias/${var.name}-alerts"
  target_key_id = aws_kms_key.alerts.key_id
}

data "aws_iam_policy_document" "alerts_key" {
  statement {
    sid    = "AllowAccountAdministration"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    actions   = ["kms:*"]
    resources = ["*"]
  }

  # The two services that publish to the topics this key protects. Scoped by
  # source account, because a key policy naming a service principal with no
  # condition is usable by that service on behalf of any account.
  statement {
    sid    = "AllowAlertPublishersToEncrypt"
    effect = "Allow"

    principals {
      type = "Service"

      identifiers = [
        "budgets.amazonaws.com",
        "events.amazonaws.com",
      ]
    }

    actions = [
      "kms:GenerateDataKey*",
      "kms:Decrypt",
    ]

    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-cost-alerts"
  kms_master_key_id = aws_kms_key.alerts.arn
  tags              = local.tags
}

data "aws_iam_policy_document" "alerts" {
  statement {
    sid    = "AllowBudgetsToPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }

    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    # Without a source-account condition, any account's budget could publish
    # into this topic.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts.json
}

# A DAILY budget, not monthly. A monthly budget tells you about a runaway on the
# 28th; a daily one tells you tomorrow morning, which is the difference between
# a surprise and an incident.
resource "aws_budgets_budget" "daily" {
  name         = "${var.name}-daily"
  budget_type  = "COST"
  limit_amount = tostring(var.daily_budget_usd)
  limit_unit   = "USD"
  time_unit    = "DAILY"

  # Forecast-based notification at the threshold: warns before the money is
  # spent rather than after.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = var.budget_alert_at_percent
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_sns_topic_arns  = [aws_sns_topic.alerts.arn]
    subscriber_email_addresses = var.budget_subscriber_emails
  }

  # And an actual-spend notification at 100%, which is the one that trips the
  # deploy pause in the pipeline.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_sns_topic_arns  = [aws_sns_topic.alerts.arn]
    subscriber_email_addresses = var.budget_subscriber_emails
  }

  tags = local.tags
}

# The pipeline's pause switch. CI reads this before deploying and refuses when
# it is "false", so a cost incident can stop deploys without anyone editing a
# workflow or revoking a role.
#
# ignore_changes on value is the whole point: an operator flips this during an
# incident, and the next Terraform apply must not quietly flip it back. The
# parameter's existence is managed here; its value is operational state.
resource "aws_ssm_parameter" "deploys_enabled" {
  name        = "/${var.name}/${var.deploy_toggle_name}"
  description = "When false, the deploy workflow refuses to promote to this environment"
  type        = "String"
  value       = "true"
  tier        = "Standard"
  tags        = local.tags

  lifecycle {
    ignore_changes = [value]
  }
}

# ---------------------------------------------------------------------------
# Account log bucket
# ---------------------------------------------------------------------------

# Destination for S3 server access logs (and, later, load balancer logs). Lives
# here rather than in the module that needs it, because it is an account-level
# concern with an account-level lifecycle: buckets come and go, this one should
# outlive them.
resource "aws_s3_bucket" "logs" {
  bucket = local.log_bucket_name
  tags   = local.tags
}

resource "aws_s3_bucket_versioning" "logs" {
  bucket = aws_s3_bucket.logs.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    apply_server_side_encryption_by_default {
      # SSE-S3: log delivery writes as a service principal, and a
      # customer-managed key here means maintaining a key policy for the
      # logging service in exchange for no confidentiality gain on request
      # metadata.
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  bucket = aws_s3_bucket.logs.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "logs" {
  bucket = aws_s3_bucket.logs.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "logs" {
  bucket     = aws_s3_bucket.logs.id
  depends_on = [aws_s3_bucket_versioning.logs]

  rule {
    id     = "expire-logs"
    status = "Enabled"

    filter {}

    expiration {
      days = var.log_retention_days
    }

    noncurrent_version_expiration {
      noncurrent_days = 7
    }
  }
}

data "aws_iam_policy_document" "logs" {
  statement {
    sid     = "AllowS3LogDelivery"
    effect  = "Allow"
    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.logs.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  statement {
    sid     = "DenyUnencryptedTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.logs.arn,
      "${aws_s3_bucket.logs.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "logs" {
  bucket     = aws_s3_bucket.logs.id
  policy     = data.aws_iam_policy_document.logs.json
  depends_on = [aws_s3_bucket_public_access_block.logs]
}
