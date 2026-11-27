# ---------------------------------------------------------------------------
# Private asset bucket + the IRSA role an EKS service account uses to read it.
#
# This is the module from Part 1 of the brief, repaired and extended. Every
# numbered BUG reference below is written up in docs/part1-terraform-bugs.md.
# ---------------------------------------------------------------------------

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  # Bucket names are global, so the account id is what makes this one unique.
  # Derived here rather than passed in: a caller that has to compose a bucket
  # name is a caller that can compose a different one next time.
  bucket_name = "${var.name}-assets-${data.aws_caller_identity.current.account_id}"

  # The provider ARN embeds the issuer: arn:aws:iam::<acct>:oidc-provider/<host
  # and path>. Splitting it out means the trust condition cannot be built from
  # an issuer that disagrees with the provider -- and makes the classic mistake
  # of passing an issuer WITH a scheme impossible, which would otherwise
  # produce a condition key that can never match and a role nothing can assume.
  oidc_issuer = split(":oidc-provider/", var.oidc_provider_arn)[1]

  # A "*" prefix means whole-bucket access, in which case an s3:prefix condition
  # on ListBucket would be noise. Anything narrower gets the condition.
  grants_whole_bucket = contains(var.read_prefixes, "*")

  object_resources = [for p in var.read_prefixes : "${aws_s3_bucket.assets.arn}/${p}"]

  tags = merge(var.tags, {
    Name      = local.bucket_name
    Component = "assets"
  })
}

resource "aws_s3_bucket" "assets" {
  bucket = local.bucket_name
  tags   = local.tags

  # BUG 3 fix: `acl = "public-read"` is gone. Nothing in this module sets an ACL
  # at all -- ACLs are disabled outright by the ownership controls below.
}

# BUG 3 fix (root cause, not just the symptom): disable ACLs entirely. With
# BucketOwnerEnforced, S3 rejects every ACL, so no future edit can reintroduce a
# public-read grant by hand or by another tool.
resource "aws_s3_bucket_ownership_controls" "assets" {
  bucket = aws_s3_bucket.assets.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

# BUG 6 fix: a bucket described as private was relying on account defaults for
# its privacy. Public access is now blocked at the bucket, independently of any
# policy or ACL mistake, and independently of the account-level setting.
resource "aws_s3_bucket_public_access_block" "assets" {
  bucket = aws_s3_bucket.assets.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "assets" {
  bucket = aws_s3_bucket.assets.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "assets" {
  bucket = aws_s3_bucket.assets.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = var.kms_key_arn == null ? "AES256" : "aws:kms"
      kms_master_key_id = var.kms_key_arn
    }

    # Caches the data key per bucket instead of per object: same protection, far
    # fewer KMS requests, which is the difference between pennies and real money
    # on an asset bucket serving many small objects.
    bucket_key_enabled = var.kms_key_arn != null
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "assets" {
  bucket = aws_s3_bucket.assets.id

  # Versioning must exist before a noncurrent-version rule can reference it.
  depends_on = [aws_s3_bucket_versioning.assets]

  rule {
    id     = "expire-noncurrent-versions"
    status = "Enabled"

    filter {}

    noncurrent_version_expiration {
      noncurrent_days = var.noncurrent_version_retention_days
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

resource "aws_s3_bucket_logging" "assets" {
  count = var.access_log_bucket == null ? 0 : 1

  bucket        = aws_s3_bucket.assets.id
  target_bucket = var.access_log_bucket
  target_prefix = "s3-access/${local.bucket_name}/"
}

# BUG 7 fix: nothing stopped a client fetching assets over plaintext HTTP or an
# obsolete TLS version. These are deny statements, so they override any Allow
# that a future identity policy might add.
data "aws_iam_policy_document" "bucket" {
  statement {
    sid     = "DenyUnencryptedTransport"
    effect  = "Deny"
    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.assets.arn,
      "${aws_s3_bucket.assets.arn}/*",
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

  statement {
    sid     = "DenyOutdatedTlsVersions"
    effect  = "Deny"
    actions = ["s3:*"]

    resources = [
      aws_s3_bucket.assets.arn,
      "${aws_s3_bucket.assets.arn}/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "NumericLessThan"
      variable = "s3:TlsVersion"
      values   = ["1.2"]
    }
  }
}

resource "aws_s3_bucket_policy" "assets" {
  bucket = aws_s3_bucket.assets.id
  policy = data.aws_iam_policy_document.bucket.json

  # Attaching a policy while block_public_policy is still being applied can race;
  # make the ordering explicit.
  depends_on = [aws_s3_bucket_public_access_block.assets]
}

# ---------------------------------------------------------------------------
# IRSA role
# ---------------------------------------------------------------------------

# BUG 2 fix: the module referenced data.aws_iam_policy_document.irsa but never
# declared it, so the configuration could not even be parsed into a plan.
#
# BUG 5 fix: the trust policy is scoped. Without the sub/aud conditions, any
# service account in the cluster that can reach the token endpoint could assume
# this role -- an in-cluster privilege escalation that no scanner reports,
# because the role itself looks perfectly ordinary.
data "aws_iam_policy_document" "irsa" {
  statement {
    sid     = "AllowClusterServiceAccountWebIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:${var.service_account.namespace}:${var.service_account.name}"]
    }

    # Without an aud condition the role trusts any audience the issuer will mint.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "assets_reader" {
  permissions_boundary = var.permissions_boundary_arn
  name                 = "${var.name}-assets-reader"
  description          = "Read-only access to ${local.bucket_name} for ${var.service_account.namespace}/${var.service_account.name}"
  assume_role_policy   = data.aws_iam_policy_document.irsa.json
  max_session_duration = 3600
  tags                 = local.tags
}

# BUG 1 fix: this referenced aws_iam_role.reader, a resource that does not exist
# (the role is named assets_reader), which is what made `terraform plan` fail.
#
# BUG 8 fix: the policy granted s3:* on *. It now grants exactly two read
# actions, on this bucket only, plus the KMS decrypt that reading SSE-KMS
# objects actually requires -- a permission the original wildcard hid, and whose
# absence would otherwise surface as a confusing AccessDenied on GetObject.
data "aws_iam_policy_document" "read" {
  statement {
    sid       = "ListBucketContents"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.assets.arn]

    dynamic "condition" {
      for_each = local.grants_whole_bucket ? [] : [1]

      content {
        test     = "StringLike"
        variable = "s3:prefix"
        values   = var.read_prefixes
      }
    }
  }

  statement {
    sid    = "ReadObjects"
    effect = "Allow"

    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
    ]

    resources = local.object_resources
  }

  dynamic "statement" {
    for_each = var.kms_key_arn == null ? [] : [1]

    content {
      sid       = "DecryptObjectsWithBucketKey"
      effect    = "Allow"
      actions   = ["kms:Decrypt"]
      resources = [var.kms_key_arn]

      # The key may only be used through S3, so a leaked role cannot decrypt
      # material that happens to be protected by the same key elsewhere.
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["s3.${data.aws_region.current.region}.amazonaws.com"]
      }
    }
  }
}

resource "aws_iam_role_policy" "assets_read" {
  name   = "assets-read"
  role   = aws_iam_role.assets_reader.id
  policy = data.aws_iam_policy_document.read.json
}
