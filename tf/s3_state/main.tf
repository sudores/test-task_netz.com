# ---------------------------------------------------------------------------
# Terraform state for this account. Applied once per account, by a human.
#
# This is not part of the platform stack and is not a module, because it is not
# composed with anything: it exists to break a cycle. CI authenticates through
# an OIDC role and keeps its state in an S3 bucket, and neither exists before
# the first apply, so something outside the pipeline has to go first. Dressing
# that up as a reusable module would only hide what it is.
#
# Nothing here says which environment it is. The bucket name is derived from the
# account id and region, so the credentials decide: run it with production
# credentials and again with staging credentials and you get two independent
# state buckets that cannot reach each other.
#
# State lives in the account it describes, following AWS Prescriptive Guidance
# rather than HashiCorp's central-admin-account pattern. The reasoning and the
# exposure that choice accepts are in
# docs/decisions/0004-state-in-each-account.md.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Resolves the session this stack is being applied with back to the identity
# that aws:PrincipalArn will actually carry. It matters because a human applying
# this stack is almost certainly using an assumed role, and
# data.aws_caller_identity.current.arn is then the *session* ARN
# (arn:aws:sts::...:assumed-role/Role/session) while every policy condition
# below compares against the *role* ARN (arn:aws:iam::...:role/Role). Putting
# the session ARN into a fence looks right, matches nothing, and locks out the
# person who applied it -- which is the specific way a deny-by-default bucket
# policy becomes an afternoon with AWS Support.
data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

locals {
  prefix = "zenith"

  # Bucket names are global, so the account id is what makes this one unique.
  # The region is in it because a platform that grows into a second region needs
  # a second bucket there, not a cross-region dependency on this one.
  bucket_name = "${local.prefix}-tfstate-${data.aws_caller_identity.current.account_id}-${data.aws_region.current.name}"
  log_bucket  = "${local.bucket_name}-logs"

  # The identities that may reach this account's own history -- its state and
  # its audit trail -- and repair the controls protecting it. Everything else is
  # fenced out by the bucket policies, including every role the platform stack
  # creates and every role a compromised platform stack could create.
  #
  # Three entries, each earning its place:
  #
  #   the account root user -- not because it should be used, but because a
  #   bucket policy that denies root is a bucket policy only AWS Support can
  #   undo, and a fence whose own repair path is a support ticket is a fence
  #   somebody will eventually remove entirely;
  #
  #   the principal applying this stack, resolved above, so that the apply which
  #   writes the fence is not the apply that locks itself out;
  #
  #   the break-glass role, which is the identity this fence exists to leave a
  #   door open for.
  bootstrap_principal_arn = (
    data.aws_iam_session_context.current.issuer_arn != ""
    ? data.aws_iam_session_context.current.issuer_arn
    : data.aws_caller_identity.current.arn
  )

  recovery_principal_arns = [
    "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root",
    local.bootstrap_principal_arn,
    aws_iam_role.break_glass.arn,
  ]

  # The trail bucket is read-only to the people who investigate and written only
  # by CloudTrail, so its fence is the recovery set and nothing else. The state
  # bucket's fence is wider, because the pipeline has to use it -- see below.
  evidence_reader_arns = local.recovery_principal_arns

  # GOVERNANCE retention on every state version, and a lifecycle that expires
  # superseded versions well after it. The order matters: expiry shorter than
  # the lock window would fight the lock forever.
  object_lock_days     = 7
  noncurrent_keep_days = 90
  access_log_keep_days = 365

  # Break-glass fence for the bucket policy, deliberately empty on a first
  # apply.
  #
  # State now lives in the same account as the workload, so the account boundary
  # is no longer keeping other roles away from it -- this list is what does.
  # Populate it on a second apply, once the exec role exists:
  #
  #   allowed_principal_arns = [
  #     "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.prefix}-<env>-terraform-exec",
  #     "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.prefix}-break-glass",
  #   ]
  #
  # Setting it before the exec role exists locks the bucket against the pipeline
  # that has to use it.
  allowed_principal_arns = []
}

# ---------------------------------------------------------------------------
# Encryption key
# ---------------------------------------------------------------------------

# A customer-managed key rather than SSE-S3, because state contains resource
# attributes that are effectively secrets -- endpoints, ARNs, and whatever a
# provider decided to persist. A CMK gives key-level audit and the ability to
# revoke access without touching the bucket.
resource "aws_kms_key" "state" {
  description             = "Terraform state encryption"
  enable_key_rotation     = true
  rotation_period_in_days = 365
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "state" {
  # Stable name, so backend configuration references the alias and a key
  # replacement is not a backend change.
  name          = "alias/${local.prefix}-tfstate"
  target_key_id = aws_kms_key.state.key_id
}

# ---------------------------------------------------------------------------
# State bucket
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "state" {
  bucket = local.bucket_name

  # Must be set at creation; it cannot be added to an existing bucket.
  object_lock_enabled = true
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id

  versioning_configuration {
    status = "Enabled"
  }
}

# GOVERNANCE mode: a state version cannot be deleted inside the retention
# window, even by an administrator, without an explicit bypass permission. With
# state in the same account as the workload, this is the control that stops a
# compromised or careless role here from erasing the history of what the
# platform used to be.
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
      days = local.object_lock_days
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
      noncurrent_days = local.noncurrent_keep_days

      # A floor of recent versions regardless of age, so a quiet environment
      # never ends up with one version and no history to roll back to.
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

data "aws_iam_policy_document" "state" {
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

  # Belt and braces next to the bucket default: an explicit Put with a different
  # key, or with no encryption at all, is refused outright.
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

  # Only written when the fence is populated, because an empty allow-list would
  # lock the bucket against the only principals that could unlock it.
  dynamic "statement" {
    for_each = length(local.allowed_principal_arns) == 0 ? [] : [1]

    content {
      sid     = "DenyEveryoneOutsideAllowedPrincipals"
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
        values   = local.allowed_principal_arns
      }
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}
