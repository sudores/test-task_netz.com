# ---------------------------------------------------------------------------
# CI/CD identity: the GitHub OIDC provider and the only two roles GitHub can
# assume in this account.
#
# There are no IAM users and no access keys anywhere in this platform. Every
# credential is a short-lived web-identity session, and the trust policies are
# pinned on four claims at once:
#
#   aud               = sts.amazonaws.com
#   sub               = repo:ORG/REPO:environment:<env>   (requires a GitHub
#                       Environment, which is what carries the approval gate)
#   job_workflow_ref  = ORG/REPO/.github/workflows/<file>@refs/heads/<branch>
#                       (the file that defines the job, which for a reusable
#                       workflow is the reusable one -- not the entrypoint)
#   job_workflow_sha  = <commit>                          (optional, see below)
#   runner_environment= github-hosted                     (see below)
#
# The sub pin on `environment:` is the load-bearing one for approvals: a job
# that does not declare `environment: prod` gets a token whose sub does not
# match, so bypassing the approval gate does not produce usable credentials --
# the gate is enforced by IAM, not only by GitHub's UI.
#
# What that pin does *not* buy, stated plainly because it is easy to overstate:
# the sub claim proves the job declared the environment, not that the
# environment has any protection rules on it. Required reviewers, a wait timer
# and a branch restriction are repository settings in GitHub, invisible from
# here and unassertable by Terraform. If nobody configures them, `environment:
# prod` is a label and the approval gate does not exist. The IAM pin is what
# makes the label impossible to skip; a human still has to make the label mean
# something, and SECURITY.md is where that is written down.
# ---------------------------------------------------------------------------

locals {
  oidc_host = "token.actions.githubusercontent.com"

  workflow_refs = {
    for role, paths in var.workflows :
    role => [for path in paths : "${var.repository}/${path}@refs/heads/${var.default_branch}"]
  }

  # Where to look for the workflow files the trust policies name. path.root is
  # the root module's directory (tf/), and the workflows are a sibling of it, so
  # the default holds for every way this repository is actually applied --
  # including CI's `terraform -chdir=tf`. Overridable because a precondition
  # that cannot be pointed at the right tree is a precondition somebody deletes.
  repo_root = coalesce(var.repository_root, "${path.root}/..")

  # Trusted refs whose workflow file is not in this commit. A non-empty list is
  # a plan error -- see the preconditions on the roles below.
  missing_workflow_files = {
    for role, paths in var.workflows :
    role => [for path in paths : path if !fileexists("${local.repo_root}/${path}")]
    if length([for path in paths : path if !fileexists("${local.repo_root}/${path}")]) > 0
  }

  tags = merge(var.tags, { Component = "cicd-identity" })
}

# The thumbprints are GitHub's well-known intermediate CA fingerprints. Since
# 2023 AWS validates this specific provider against its own trust store and
# ignores the list, but the argument is still required. They are written as
# literals rather than fetched with data.tls_certificate on purpose: fetching
# means the trust anchor is whatever the network returned during the last plan.
resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
  thumbprint_list = [
    "6938fd4d98bab03faadb97b34396831e3780aea1",
    "1c58a3a8518e8759bf075b76b750d4f2df264fee",
  ]

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Trust policies
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "trust" {
  for_each = local.workflow_refs

  statement {
    sid     = "AllowGitHubWorkflow"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Pinned to the GitHub Environment, not to a branch. A branch condition is
    # satisfied by any workflow running on that branch; an environment
    # condition additionally requires passing whatever protection rules that
    # environment carries.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["repo:${var.repository}:environment:${var.env}"]
    }

    # The exact workflow file, or files. Without this, any workflow in the
    # repository that can reach the environment can assume the role.
    #
    # StringEquals against a list is an OR, which is what makes a role usable
    # from more than one workflow without widening anything else -- and the
    # claim names the file that defines the job, so a reusable workflow is its
    # own entry. See the variable's description.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:job_workflow_ref"
      values   = each.value
    }

    # The exact bytes of that file, when pinning is enabled.
    dynamic "condition" {
      for_each = var.pinned_workflow_sha == null ? [] : [1]

      content {
        test     = "StringEquals"
        variable = "${local.oidc_host}:job_workflow_sha"
        values   = [var.pinned_workflow_sha]
      }
    }

    # GitHub-hosted runners only. A self-hosted runner is a machine somebody
    # owns: it sees the OIDC token in its own filesystem and environment, and
    # whoever can register a runner for a repository can therefore mint this
    # role's credentials without touching the repository's code at all. This
    # platform runs nothing self-hosted, so the claim costs nothing to pin and
    # removes a path that leaves no trace in Git.
    dynamic "condition" {
      for_each = var.require_github_hosted_runner ? [1] : []

      content {
        test     = "StringEquals"
        variable = "${local.oidc_host}:runner_environment"
        values   = ["github-hosted"]
      }
    }
  }
}

# ---------------------------------------------------------------------------
# Terraform exec role
# ---------------------------------------------------------------------------

# Ordering hazard, and the reason for the precondition below.
#
# A trust policy names a workflow file by path. IAM has no idea whether that
# path exists: a ref naming a file that is not in the repository is a role that
# is live, assumable, and waiting for whoever creates that path first. It is
# pre-authorisation, and it is worse than a missing role, because nothing fails
# while the slot sits open -- the role simply has no legitimate user, so nobody
# notices it has an illegitimate one. Reviewing the workflow that lands in the
# slot is the only remaining control, and a reviewer looking at a new workflow
# file has no reason to know that an IAM role already trusts it.
#
# Terraform can check what IAM cannot, because the workflow files and this
# configuration are in the same commit: fileexists() over every trusted path,
# as a precondition, so a trust for a file that is not here is a plan error
# rather than an open slot. It is not a security control against an attacker --
# anyone who can change this file can change the precondition -- it is a
# control against the sequencing accident, which is how the slot got opened.
#
# The remaining exposure is the window itself: between an apply that trusts
# `.github/workflows/terraform.yml` and the commit that creates it, this role
# is claimable by any file at that path. The precondition closes the window by
# refusing to apply in the first place. What it cannot do is un-trust a path
# that a previous apply already wrote into IAM, which is why the deny boundary
# below assumes the role may be held by somebody who should not have it.
resource "aws_iam_role" "terraform_exec" {
  name                 = "${var.name}-terraform-exec"
  description          = "Applies the platform stack from ${join(", ", var.workflows["terraform"])}"
  assume_role_policy   = data.aws_iam_policy_document.trust["terraform"].json
  max_session_duration = 3600
  tags                 = local.tags

  lifecycle {
    precondition {
      condition     = !contains(keys(local.missing_workflow_files), "terraform")
      error_message = "The terraform role trusts workflow files that are not in this commit: ${join(", ", lookup(local.missing_workflow_files, "terraform", []))}. A trusted ref naming a file that does not exist is a pre-authorised slot -- create the workflow, or stop trusting it."
    }
  }
}

# PowerUserAccess plus the deny boundary below, rather than a hand-written
# allow-list.
#
# This is a deliberate, uncomfortable choice and worth defending: an allow-list
# for a stack that provisions VPC, EKS, ECR, KMS, IAM, Secrets Manager, SSM,
# Budgets and SNS is several hundred statements that drift the moment a resource
# type is added, and a drifted allow-list fails closed in the middle of an
# apply -- which is how half-built infrastructure happens. Instead: a broad
# allow, an explicit deny that blocks privilege escalation and audit tampering,
# and a plan to narrow it from real CloudTrail data using IAM Access Analyzer
# policy generation once there are a few weeks of applies to generate from.
resource "aws_iam_role_policy_attachment" "terraform_exec_power" {
  role       = aws_iam_role.terraform_exec.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# PowerUserAccess excludes IAM, and this stack creates IAM roles, so the IAM it
# needs is granted explicitly -- and only on this platform's own names.
data "aws_iam_policy_document" "terraform_exec" {
  statement {
    sid    = "ManagePlatformIamRoles"
    effect = "Allow"

    actions = [
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:GetRole",
      "iam:ListRoles",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
      "iam:UpdateAssumeRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:ListRoleTags",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:GetRolePolicy",
      "iam:ListRolePolicies",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
      "iam:PassRole",
    ]

    resources = [
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/AmazonEKS*",
    ]
  }

  statement {
    sid    = "ManagePlatformOidcProvider"
    effect = "Allow"

    actions = [
      "iam:CreateOpenIDConnectProvider",
      "iam:DeleteOpenIDConnectProvider",
      "iam:GetOpenIDConnectProvider",
      "iam:ListOpenIDConnectProviders",
      "iam:TagOpenIDConnectProvider",
      "iam:UpdateOpenIDConnectProviderThumbprint",
    ]

    resources = ["*"]
  }

  # --- deny boundary -------------------------------------------------------

  # State lives in this account (docs/decisions/0004-state-in-each-account.md),
  # so the exec role can reach it through PowerUserAccess without an extra
  # grant -- and could also weaken or erase it. These denies draw the line
  # between "may read and write state" and "may rewrite the history of what
  # this platform used to be".
  #
  # Matched by name pattern rather than by ARN, because the bucket is created by
  # a different stack and there is no output to reference. A deny that is
  # slightly too broad is the safe direction for this to err in.
  statement {
    sid    = "DenyWeakeningStateProtections"
    effect = "Deny"

    actions = [
      "s3:DeleteBucket",
      "s3:DeleteBucketPolicy",
      "s3:PutBucketPolicy",
      "s3:PutBucketVersioning",
      "s3:PutBucketObjectLockConfiguration",
      "s3:PutLifecycleConfiguration",
      "s3:PutEncryptionConfiguration",
      "s3:PutBucketLogging",
    ]

    resources = ["arn:aws:s3:::*-tfstate-*"]
  }

  # Deleting a specific object *version* is how state history is erased. Object
  # Lock already refuses it; this makes the refusal independent of the lock
  # window, and leaves ordinary unversioned deletes (which is how the backend
  # releases its .tflock) working.
  statement {
    sid    = "DenyErasingStateHistory"
    effect = "Deny"

    actions = [
      "s3:DeleteObjectVersion",
      "s3:BypassGovernanceRetention",
    ]

    resources = ["arn:aws:s3:::*-tfstate-*/*"]
  }


  # Self-modification. Without this, a compromised pipeline rewrites its own
  # trust policy and the workflow pinning above becomes decorative.
  statement {
    sid    = "DenySelfModification"
    effect = "Deny"

    actions = [
      "iam:UpdateAssumeRolePolicy",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:DeleteRole",
    ]

    resources = [aws_iam_role.terraform_exec.arn]
  }

  statement {
    sid    = "DenyLongLivedCredentials"
    effect = "Deny"

    actions = [
      "iam:CreateUser",
      "iam:CreateAccessKey",
      "iam:CreateLoginProfile",
      "iam:UpdateLoginProfile",
      "iam:CreateSAMLProvider",
    ]

    resources = ["*"]
  }

  statement {
    sid    = "DenyAuditTampering"
    effect = "Deny"

    actions = [
      "cloudtrail:DeleteTrail",
      "cloudtrail:StopLogging",
      "cloudtrail:UpdateTrail",
      "cloudtrail:PutEventSelectors",
      "guardduty:DeleteDetector",
      "guardduty:UpdateDetector",
      "config:DeleteConfigRule",
      "config:StopConfigurationRecorder",
    ]

    resources = ["*"]
  }

  statement {
    sid    = "DenyAccountAndOrganizationChanges"
    effect = "Deny"

    actions = [
      "organizations:*",
      "account:*",
      "iam:DeleteAccountPasswordPolicy",
    ]

    resources = ["*"]
  }
}

data "aws_caller_identity" "current" {}

resource "aws_iam_role_policy" "terraform_exec" {
  name   = "platform-iam-and-deny-boundary"
  role   = aws_iam_role.terraform_exec.id
  policy = data.aws_iam_policy_document.terraform_exec.json
}

# ---------------------------------------------------------------------------
# Deploy role
# ---------------------------------------------------------------------------

# Builds and publishes artifacts. It cannot touch infrastructure, cannot read
# secrets, and cannot deploy: deployment is ArgoCD pulling from Git, so the
# pipeline never needs cluster credentials at all.
resource "aws_iam_role" "deploy" {
  name                 = "${var.name}-deploy"
  description          = "Pushes signed images from ${join(", ", var.workflows["deploy"])}"
  assume_role_policy   = data.aws_iam_policy_document.trust["deploy"].json
  max_session_duration = 3600
  tags                 = local.tags

  lifecycle {
    precondition {
      condition     = !contains(keys(local.missing_workflow_files), "deploy")
      error_message = "The deploy role trusts workflow files that are not in this commit: ${join(", ", lookup(local.missing_workflow_files, "deploy", []))}. See the ordering hazard above aws_iam_role.terraform_exec."
    }
  }
}

data "aws_iam_policy_document" "deploy" {
  statement {
    sid       = "GetRegistryAuthToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this action does not support resource-level scoping
  }

  statement {
    sid    = "PushToOneRepository"
    effect = "Allow"

    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:CompleteLayerUpload",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]

    resources = [var.registry_arn]
  }

  # Read-only on the pause switch. The pipeline must be able to see that prod
  # deploys are paused; it must not be able to un-pause itself.
  statement {
    sid       = "ReadDeployToggle"
    effect    = "Allow"
    actions   = ["ssm:GetParameter"]
    resources = [var.deploy_toggle_parameter_arn]
  }

  statement {
    sid    = "DenyImageDeletion"
    effect = "Deny"

    actions = [
      "ecr:BatchDeleteImage",
      "ecr:DeleteRepository",
      "ecr:PutImageTagMutability",
      "ecr:SetRepositoryPolicy",
    ]

    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "publish-artifacts"
  role   = aws_iam_role.deploy.id
  policy = data.aws_iam_policy_document.deploy.json
}
