# ---------------------------------------------------------------------------
# The evidence store: where the account's CloudTrail delivers, and the key it
# is encrypted with.
#
# This is in the bootstrap stack, applied by a human, rather than in the
# platform stack next to the trail that writes to it. That is the entire point
# of the control and it is worth being blunt about why: the platform stack is
# applied by a role that holds PowerUserAccess, and a trail whose bucket is
# owned by the principal under investigation is not evidence. It is a log file
# that will be missing exactly when it matters -- the escalation chain in
# modules/cicd-identity is three API calls long, and emptying a bucket is one
# more. So the bucket, its key and its policies are created by an identity the
# pipeline does not have and cannot obtain, the pipeline's own deny boundary
# refuses every write and delete against this bucket by name, and the bucket
# policy refuses the same thing again from the resource side, where a
# newly-created sibling role is just as unwelcome as the role that created it.
#
# The collectors -- the trail itself and the GuardDuty detector -- do live in
# the platform stack (tf/modules/detection), because what they watch changes
# with the platform and that change should go through review and a plan. The
# split is deliberate: configuration of detection is the pipeline's business,
# the record is not.
# ---------------------------------------------------------------------------

locals {
  # No region in the name, unlike the state bucket: a multi-region trail has
  # exactly one destination, so a per-region bucket would be a second bucket
  # nothing writes to. The account id is still what makes the name unique.
  #
  # The platform stack composes this same name in tf/main.tf, from the same two
  # parts, because there is no output to read across a state boundary. It is the
  # same arrangement as the backend configuration in tf/envs/, and the same
  # failure mode: changing the name here means changing it there.
  evidence_bucket_name = "${local.prefix}-cloudtrail-${data.aws_caller_identity.current.account_id}"

  # Trails this bucket accepts delivery from, as a pattern rather than an ARN,
  # because the trail is created by the other stack and its name carries the
  # environment this stack deliberately does not know.
  trail_arn_pattern = "arn:aws:cloudtrail:*:${data.aws_caller_identity.current.account_id}:trail/${local.prefix}-*"

  # Long enough to investigate something noticed late. CloudTrail's 90-day
  # Event history is free but covers management events only and cannot be
  # queried beyond that window, which is how an incident discovered in month
  # four becomes unanswerable.
  evidence_keep_days = 400
}

# ---------------------------------------------------------------------------
# Encryption key
# ---------------------------------------------------------------------------

# SSE-KMS rather than SSE-S3, and a customer-managed key rather than the AWS
# managed one, for a reason specific to audit logs: with a CMK, reading the
# trail requires kms:Decrypt on this key, so "who read the audit log" is itself
# an auditable event and revoking access is a key policy change rather than a
# bucket policy change. The cost is one key, one dollar a month, plus the risk
# that a wrong key policy makes CloudTrail fail to deliver -- which is why the
# service grant below is the documented one and nothing more.
resource "aws_kms_key" "evidence" {
  description             = "CloudTrail log encryption"
  enable_key_rotation     = true
  rotation_period_in_days = 365

  # Long window on purpose. A scheduled deletion on this key is either a
  # mistake or an attack, and 30 days is how long somebody has to notice.
  deletion_window_in_days = 30

  policy = data.aws_iam_policy_document.evidence_key.json
}

resource "aws_kms_alias" "evidence" {
  name          = "alias/${local.prefix}-cloudtrail"
  target_key_id = aws_kms_key.evidence.key_id
}

data "aws_iam_policy_document" "evidence_key" {
  # The account's own administrative access. Present because a KMS key whose
  # policy does not delegate to IAM is a key that can become unmanageable, and
  # an unmanageable key holding the only copy of the audit log is its own
  # incident. It is also what the deny below is for: delegating to IAM means
  # the pipeline's PowerUserAccess reaches this key, so the delegation has to be
  # taken back from exactly the principals it should not have reached.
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

  # CloudTrail's own grant, as documented by AWS: encrypt only, scoped to this
  # account's trails by encryption context, so the key cannot be used to write
  # into this bucket on behalf of someone else's trail.
  statement {
    sid    = "AllowCloudTrailToEncrypt"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions = [
      "kms:GenerateDataKey*",
      "kms:DescribeKey",
    ]

    resources = ["*"]

    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:cloudtrail:arn"
      values   = [local.trail_arn_pattern]
    }
  }

  # And the platform's roles, held away from the key by name pattern.
  #
  # A pattern rather than the two known role ARNs, and not only because they
  # belong to another stack: the threat is a role that does not exist yet,
  # created by a compromised pipeline under this platform's own prefix, so a
  # deny naming today's roles would be a deny naming the wrong ones. The
  # break-glass role is named `${local.prefix}-break-glass` and therefore
  # matches that same pattern, which would leave the recovery identity unable to
  # repair the key -- so it is carved back out by the second condition. The
  # account root user does not match the pattern and needs no exemption.
  statement {
    sid    = "DenyPlatformRolesEverythingButDecrypt"
    effect = "Deny"

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    actions = [
      "kms:ScheduleKeyDeletion",
      "kms:DisableKey",
      "kms:DisableKeyRotation",
      "kms:PutKeyPolicy",
      "kms:CreateGrant",
      "kms:RetireGrant",
      "kms:RevokeGrant",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:ReplicateKey",
    ]

    resources = ["*"]

    condition {
      test     = "ArnLike"
      variable = "aws:PrincipalArn"
      values   = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.prefix}-*"]
    }

    condition {
      test     = "ArnNotEquals"
      variable = "aws:PrincipalArn"
      values   = [aws_iam_role.break_glass.arn]
    }
  }
}

# ---------------------------------------------------------------------------
# The bucket
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "evidence" {
  bucket = local.evidence_bucket_name
}

resource "aws_s3_bucket_versioning" "evidence" {
  bucket = aws_s3_bucket.evidence.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "evidence" {
  bucket = aws_s3_bucket.evidence.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.evidence.arn
    }

    # One data key per bucket rather than per object. CloudTrail writes a lot of
    # small objects, and without this every one of them is a KMS request.
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "evidence" {
  bucket = aws_s3_bucket.evidence.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "evidence" {
  bucket = aws_s3_bucket.evidence.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "evidence" {
  bucket     = aws_s3_bucket.evidence.id
  depends_on = [aws_s3_bucket_versioning.evidence]

  rule {
    id     = "expire-trail-objects"
    status = "Enabled"

    filter {}

    expiration {
      days = local.evidence_keep_days
    }

    noncurrent_version_expiration {
      # CloudTrail never overwrites an object, so a noncurrent version here is
      # either a delete marker's predecessor or somebody doing something they
      # should not. Kept briefly rather than immediately, so that something is
      # left to look at.
      noncurrent_days = 30
    }
  }
}

# Deliberately no Object Lock, unlike the state bucket.
#
# What it would add: protection against the two identities this design trusts
# to repair things -- the break-glass role and the account root user -- and
# against a mistake in the policy below. What it would cost: COMPLIANCE mode
# retention cannot be shortened or removed by anybody, including root, so every
# object is paid for until its window expires regardless of the lifecycle rule
# above, and a wrong retention period on an append-only trail bucket is a
# multi-year bill nobody can cancel. The weaker control is chosen knowingly:
# writes and deletes are refused to every platform principal from two
# directions at once, the trail's own log file validation makes modification
# detectable, and the identities that remain are the ones whose use is alarmed.

data "aws_iam_policy_document" "evidence" {
  # CloudTrail's write grant, in the shape AWS documents, with one deliberate
  # omission: there is no s3:x-amz-acl condition. The published template
  # requires bucket-owner-full-control, which is an ACL header, and this bucket
  # sets BucketOwnerEnforced -- so ACLs are disabled, CloudTrail does not send
  # the header, and a StringEquals on it would refuse every delivery while
  # looking like extra rigour.
  statement {
    sid     = "AllowCloudTrailDelivery"
    effect  = "Allow"
    actions = ["s3:PutObject"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    resources = ["${aws_s3_bucket.evidence.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = [local.trail_arn_pattern]
    }
  }

  # CloudTrail reads the bucket ACL before its first delivery and refuses to
  # start without it.
  statement {
    sid     = "AllowCloudTrailToCheckTheBucket"
    effect  = "Allow"
    actions = ["s3:GetBucketAcl"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    resources = [aws_s3_bucket.evidence.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }

  # The fence. Everything that is not CloudTrail delivering, or one of the
  # identities that may read and repair, is refused.
  #
  # Two conditions, ANDed, and the second one is the part that is easy to get
  # wrong: aws:PrincipalArn is absent for a service principal, and an
  # ArnNotLike against an absent key matches -- so a fence written with the
  # first condition alone would deny CloudTrail's own delivery and the trail
  # would fail to start, loudly but confusingly. aws:PrincipalServiceName is
  # how the service is let back through.
  #
  # The platform's exec role is not in the fence, so the net effect is that it
  # cannot read the trail either. Its own deny boundary stops short of denying
  # reads on purpose -- a resource this sensitive should decide who reads it
  # from the resource side, in one place, rather than in an identity policy that
  # would have to be edited the day an investigator needs that access.
  statement {
    sid     = "DenyEveryoneOutsideTheFence"
    effect  = "Deny"
    actions = ["s3:*"]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    resources = [
      aws_s3_bucket.evidence.arn,
      "${aws_s3_bucket.evidence.arn}/*",
    ]

    condition {
      test     = "ArnNotLike"
      variable = "aws:PrincipalArn"
      values   = local.evidence_reader_arns
    }

    condition {
      test     = "StringNotEquals"
      variable = "aws:PrincipalServiceName"
      values   = ["cloudtrail.amazonaws.com"]
    }
  }

  # Belt and braces: nobody at all overwrites or erases a delivered log file,
  # including the identities inside the fence. Repair means changing the policy
  # first, which is a management event, recorded.
  statement {
    sid    = "DenyEveryoneErasingDeliveredLogs"
    effect = "Deny"

    actions = [
      "s3:DeleteObject",
      "s3:DeleteObjectVersion",
      "s3:PutObjectRetention",
      "s3:PutObjectLegalHold",
      "s3:BypassGovernanceRetention",
    ]

    principals {
      type        = "AWS"
      identifiers = ["*"]
    }

    resources = ["${aws_s3_bucket.evidence.arn}/*"]
  }

  statement {
    sid     = "DenyUnencryptedTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.evidence.arn,
      "${aws_s3_bucket.evidence.arn}/*",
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

resource "aws_s3_bucket_policy" "evidence" {
  bucket     = aws_s3_bucket.evidence.id
  policy     = data.aws_iam_policy_document.evidence.json
  depends_on = [aws_s3_bucket_public_access_block.evidence]

  lifecycle {
    precondition {
      condition     = length(local.evidence_reader_arns) > 0
      error_message = "The evidence bucket fence is empty, which would deny every principal including the ones that have to read the trail. Populate local.evidence_reader_arns."
    }
  }
}
