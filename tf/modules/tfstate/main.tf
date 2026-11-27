# ---------------------------------------------------------------------------
# Terraform state, in a dedicated state account.
#
# This is HashiCorp's administrative-account pattern: the bucket lives in one
# account, and each workload account's Terraform exec role assumes a role here
# that can reach only its own key prefix.
#
# AWS Prescriptive Guidance recommends the opposite -- state inside each
# environment's own account. The disagreement is real and the tradeoff is in
# README Key Decisions: a central state account is one place to audit, back up
# and lock down, at the cost of becoming a cross-environment trust hub. The
# mitigations are all here: a role per environment, prefix-scoped policies, no
# human principals in the happy path, versioning, object lock, SSE-KMS and
# access logging.
#
# Applied once by a human during bootstrap (see tf/s3_state/README.md), then never
# again by CI -- CI cannot create the backend it needs in order to run.
# ---------------------------------------------------------------------------

locals {
  # Derived from the roles themselves rather than rebuilt from the naming
  # convention: a policy that fences the bucket to a hand-written ARN is a
  # policy that silently stops matching the day the name changes.
  env_role_arns = [for role in aws_iam_role.env : role.arn]
}

data "aws_caller_identity" "state" {}

# ---------------------------------------------------------------------------
# Encryption key
# ---------------------------------------------------------------------------

# A customer-managed key rather than SSE-S3, because state files contain
# resource attributes that are effectively secrets (endpoints, ARNs, and
# whatever a provider decided to persist). A CMK gives key-level audit and the
# ability to revoke access without touching the bucket.
#
# No cross-account key policy is needed: the per-env roles live in this account,
# so their IAM policies are sufficient and the default key policy stays intact.
resource "aws_kms_key" "state" {
  description             = "Terraform state encryption"
  enable_key_rotation     = true
  rotation_period_in_days = 365
  deletion_window_in_days = 30
  tags                    = var.tags
}

resource "aws_kms_alias" "state" {
  name          = "alias/zenith-tfstate"
  target_key_id = aws_kms_key.state.key_id
}

# ---------------------------------------------------------------------------
# State bucket
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "state" {
  bucket = var.bucket_name

  # Must be set at creation; it cannot be added to an existing bucket.
  object_lock_enabled = true

  tags = var.tags
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# GOVERNANCE mode: a state version cannot be deleted for the retention window,
# even by an administrator, without an explicit bypass permission.
#
# Interaction with S3-native locking, which matters and is easy to get wrong:
# the backend creates and then deletes a `.tflock` object on every run. Deleting
# an object *version* is blocked by the lock, but the backend issues an
# unversioned delete, which writes a delete marker instead -- permitted. So
# locking keeps working, at the cost of one retained version per run, which the
# lifecycle rule below clears once retention has passed.
resource "aws_s3_bucket_object_lock_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    default_retention {
      mode = "GOVERNANCE"
      days = var.object_lock_retention_days
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.state.arn
    }

    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket = aws_s3_bucket.state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket     = aws_s3_bucket.state.id
  depends_on = [aws_s3_bucket_versioning.state]

  rule {
    id     = "expire-superseded-state-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_retention_days

      # Keep a floor of recent versions regardless of age, so a quiet
      # environment never ends up with a single version and no history.
      newer_noncurrent_versions = 10
    }
  }

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }
}

resource "aws_s3_bucket_logging" "state" {
  bucket        = aws_s3_bucket.state.id
  target_bucket = aws_s3_bucket.logs.id
  target_prefix = "state-access/"
}

data "aws_iam_policy_document" "state_bucket" {
  statement {
    sid     = "DenyUnencryptedTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.state.arn,
      "${aws_s3_bucket.state.arn}/*",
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

  # Belt and braces next to the bucket default: an explicit Put with the wrong
  # algorithm, or with a different KMS key, is refused outright.
  statement {
    sid     = "DenyWrongEncryptionKey"
    effect  = "Deny"
    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.state.arn}/*"]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "StringNotEquals"
      variable = "s3:x-amz-server-side-encryption-aws-kms-key-id"
      values   = [aws_kms_key.state.arn]
    }
  }

  # Optional break-glass fence. Only written when admin principals are supplied,
  # because an empty allow-list here would lock the bucket to nobody at all.
  dynamic "statement" {
    for_each = length(var.admin_principal_arns) == 0 ? [] : [1]

    content {
      sid     = "DenyEveryoneOutsideStateRolesAndAdmins"
      effect  = "Deny"
      actions = ["s3:*"]

      resources = [
        aws_s3_bucket.state.arn,
        "${aws_s3_bucket.state.arn}/*",
      ]

      principals {
        type        = "*"
        identifiers = ["*"]
      }

      condition {
        test     = "ArnNotLike"
        variable = "aws:PrincipalArn"
        values   = concat(local.env_role_arns, var.admin_principal_arns)
      }
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}

# ---------------------------------------------------------------------------
# Access-log bucket
# ---------------------------------------------------------------------------

# SSE-S3 rather than the CMK: S3 log delivery writes as a service principal, and
# pointing it at a customer-managed key means maintaining a key policy for the
# logging service for no real gain -- these objects contain request metadata,
# not state.
#
# This bucket does not log to itself, which Trivy's bucket-logging check will
# flag. That finding is accepted rather than suppressed; the justification is
# here, and CI reports it rather than hiding it behind an inline ignore.
resource "aws_s3_bucket" "logs" {
  bucket = var.log_bucket_name
  tags   = var.tags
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
    id     = "expire-access-logs"
    status = "Enabled"

    filter {}

    expiration {
      days = 365
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }
  }
}

data "aws_iam_policy_document" "logs_bucket" {
  statement {
    sid     = "AllowS3LogDelivery"
    effect  = "Allow"
    actions = ["s3:PutObject"]

    resources = ["${aws_s3_bucket.logs.arn}/*"]

    principals {
      type        = "Service"
      identifiers = ["logging.s3.amazonaws.com"]
    }

    # Without these two conditions the policy is a confused-deputy hole: any
    # account's bucket could be configured to deliver logs here.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.state.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [aws_s3_bucket.state.arn]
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
  policy     = data.aws_iam_policy_document.logs_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.logs]
}

# ---------------------------------------------------------------------------
# One role per environment
# ---------------------------------------------------------------------------

# The trust policy names that environment's exec role exactly. This is the
# binding that makes a cross-wired backend/credential pair fail at `init`:
# staging credentials cannot assume the prod state role, so they can never read
# or write prod state, whatever the backend file says.
data "aws_iam_policy_document" "assume" {
  for_each = var.envs

  statement {
    sid     = "AllowEnvironmentExecRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${each.value.account_id}:role/${each.value.exec_role_name}"]
    }
  }
}

resource "aws_iam_role" "env" {
  for_each = var.envs

  name                 = "zenith-tfstate-${each.key}"
  description          = "Terraform state access for the ${each.key} environment"
  assume_role_policy   = data.aws_iam_policy_document.assume[each.key].json
  max_session_duration = 3600
  tags                 = var.tags
}

data "aws_iam_policy_document" "env" {
  for_each = var.envs

  statement {
    sid       = "ListOwnPrefixOnly"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]

    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["platform/${each.key}/*"]
    }
  }

  # Get/Put/Delete on this environment's prefix only. Delete is required: it is
  # how S3-native locking releases the .tflock object.
  statement {
    sid    = "ReadWriteOwnStateAndLock"
    effect = "Allow"

    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]

    resources = ["${aws_s3_bucket.state.arn}/platform/${each.key}/*"]
  }

  statement {
    sid    = "UseStateKey"
    effect = "Allow"

    actions = [
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey",
      "kms:DescribeKey",
    ]

    resources = [aws_kms_key.state.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["s3.${data.aws_region.current.name}.amazonaws.com"]
    }
  }
}

data "aws_region" "current" {}

resource "aws_iam_role_policy" "env" {
  for_each = var.envs

  name   = "state-access"
  role   = aws_iam_role.env[each.key].id
  policy = data.aws_iam_policy_document.env[each.key].json
}
