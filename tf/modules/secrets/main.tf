# ---------------------------------------------------------------------------
# Secrets.
#
# This module creates secret *containers* and the IRSA role that reads them.
# It never creates an aws_secretsmanager_secret_version, so no secret material
# is in the configuration, in a plan, or in state. Values are written out of
# band -- by a human with break-glass access, or by whatever issues them -- and
# External Secrets Operator projects them into the cluster as Kubernetes
# Secrets. Nothing is committed to Git, which is the requirement the brief
# states and the part everyone gets wrong by committing a sealed-secret and
# calling it solved.
# ---------------------------------------------------------------------------

locals {
  # Same derivation as modules/assets: the provider ARN already contains the
  # issuer host and path, so taking both as inputs would only create a way to
  # pass two values that disagree.
  oidc_issuer = split(":oidc-provider/", var.oidc_provider_arn)[1]

  tags = merge(var.tags, { Component = "secrets" })
}

# A dedicated key, not the account default. Key-level revocation is the useful
# property: disabling this key makes every platform secret unreadable
# immediately, cluster-wide, without touching IAM or the secrets themselves.
resource "aws_kms_key" "secrets" {
  description             = "${var.name} platform secrets"
  enable_key_rotation     = true
  rotation_period_in_days = 365
  deletion_window_in_days = 30
  tags                    = local.tags
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/${var.name}-secrets"
  target_key_id = aws_kms_key.secrets.key_id
}

resource "aws_secretsmanager_secret" "this" {
  for_each = toset(var.secret_names)

  name                    = "${var.name}/${each.key}"
  description             = "Managed container; value written out of band, never by Terraform"
  kms_key_id              = aws_kms_key.secrets.arn
  recovery_window_in_days = var.recovery_window_days

  tags = local.tags
}

# ---------------------------------------------------------------------------
# External Secrets Operator role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "operator_trust" {
  statement {
    sid     = "AllowSecretsOperatorServiceAccount"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:sub"
      values   = ["system:serviceaccount:${var.operator_service_account.namespace}:${var.operator_service_account.name}"]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_issuer}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "operator" {
  permissions_boundary = var.permissions_boundary_arn
  name                 = "${var.name}-secrets-operator"
  description          = "External Secrets Operator: read platform secrets"
  assume_role_policy   = data.aws_iam_policy_document.operator_trust.json
  max_session_duration = 3600
  tags                 = local.tags
}

data "aws_iam_policy_document" "operator" {
  statement {
    sid    = "ReadPlatformSecrets"
    effect = "Allow"

    actions = [
      "secretsmanager:GetSecretValue",
      "secretsmanager:DescribeSecret",
    ]

    # Named secrets only, not a prefix wildcard: a wildcard means the next
    # secret anyone creates in this account is readable by the cluster by
    # default, which is the opposite of what a secrets boundary is for.
    resources = [for s in aws_secretsmanager_secret.this : s.arn]
  }

  statement {
    sid       = "DecryptWithSecretsKey"
    effect    = "Allow"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.secrets.arn]

    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = ["secretsmanager.${data.aws_region.current.region}.amazonaws.com"]
    }
  }
}

data "aws_region" "current" {}

resource "aws_iam_role_policy" "operator" {
  name   = "read-platform-secrets"
  role   = aws_iam_role.operator.id
  policy = data.aws_iam_policy_document.operator.json
}
