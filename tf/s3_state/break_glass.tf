# ---------------------------------------------------------------------------
# Break-glass: the one administrative identity in this account that is not the
# pipeline.
#
# The problem it answers is in tf/main.tf, where the cluster's access entries
# named exactly one principal -- the Terraform exec role -- which is also the
# principal that can create cluster-admin for anything it likes. One
# administrator means there is nobody to notice a compromise and nobody to
# revoke it: the role that would have to be revoked is the only role that can
# revoke anything.
#
# Created here, in the stack a human applies, because the platform stack cannot
# create it. Its deny boundary refuses attaching AdministratorAccess and refuses
# creating a role without the platform's permissions boundary, and this role has
# to have the first and must not have the second -- it is the identity that
# exists to repair the boundary, so a boundary on it would mean a compromise
# that disables recovery is also a compromise that cannot be recovered from.
#
# What is actually enforced here, and what is not, because this is the finding
# most easily answered with a comforting comment:
#
#   Enforced: MFA, freshly presented, as a condition of assuming the role; a
#   one-hour session ceiling; no path to it from any role this platform creates
#   (the boundary denies sts:AssumeRole to all of them, which is what makes
#   trusting the account root principal below acceptable rather than lazy); and
#   creation and modification only from this stack, by a human.
#
#   Not enforced: two-party control. IAM has no concept of it -- a trust policy
#   evaluates one principal's request. Doing it properly needs either an
#   identity provider with an approval step in front of the group that may
#   assume this role, or AWS Systems Manager Change Manager, or the role living
#   in a separate account whose admins are different people. This account has no
#   IdP and no Organization, so the honest state of the control is: single-party
#   break-glass, with MFA, whose use is alarmed.
#
#   Also not solved: there is currently no human principal in this account at
#   all. The platform has no IAM users by design, so until an IdP exists the
#   only identity that can assume this role is the account root user. That is
#   not a comfortable answer, and it is the reason this role exists as a named,
#   stable ARN rather than as an instruction in a runbook: an IdP group or an
#   IAM user can be pointed at it later without the pipeline being involved,
#   and the cluster access entry and the evidence fences already name it.
#
# Its use is meant to be an event, not a habit: tf/modules/detection raises an
# alarm on AssumeRole against this role, so reaching for it tells somebody.
# ---------------------------------------------------------------------------

locals {
  break_glass_role_name = "${local.prefix}-break-glass"

  # Fresh MFA, not merely MFA at some point in the session. An hour matches the
  # session ceiling: longer, and the condition stops meaning "a human is at the
  # keyboard right now".
  break_glass_mfa_max_age_seconds = 3600
}

data "aws_iam_policy_document" "break_glass_trust" {
  statement {
    sid     = "AllowAccountHumansWithFreshMfa"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    # The account itself, which in a trust policy means "any principal in this
    # account that is also permitted sts:AssumeRole by its own policies". That
    # is a wide-looking principal with a narrow real meaning here: every role
    # this platform creates carries a permissions boundary that denies
    # sts:AssumeRole outright, so none of them can use this door no matter what
    # is attached to them. What is left is identities created outside the
    # pipeline -- today the root user, later an IdP's admin group.
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }

    condition {
      test     = "Bool"
      variable = "aws:MultiFactorAuthPresent"
      values   = ["true"]
    }

    condition {
      test     = "NumericLessThan"
      variable = "aws:MultiFactorAuthAge"
      values   = [tostring(local.break_glass_mfa_max_age_seconds)]
    }
  }
}

resource "aws_iam_role" "break_glass" {
  name                 = local.break_glass_role_name
  description          = "Human break-glass administrator. Use is alarmed; see tf/s3_state/break_glass.tf"
  assume_role_policy   = data.aws_iam_policy_document.break_glass_trust.json
  max_session_duration = 3600

  # No permissions_boundary, and that is the whole design rather than an
  # omission: this is the identity that repairs the boundary.
}

# AdministratorAccess rather than a narrower policy, because the failure this
# role exists for is unknown in advance. A break-glass role scoped to the
# repairs somebody anticipated is a break-glass role that does not work during
# the incident nobody anticipated -- and the compensating controls are the ones
# that belong on an identity like this: MFA, a short session, a name that is
# alarmed, and an audit trail it cannot reach to edit.
resource "aws_iam_role_policy_attachment" "break_glass_admin" {
  role       = aws_iam_role.break_glass.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
