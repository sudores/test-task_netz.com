# ---------------------------------------------------------------------------
# Detection: the account's CloudTrail, its GuardDuty detector, and alarms on
# the handful of API calls that mean a preventive control has been bypassed.
#
# Why this module exists at all, stated once and plainly: every other control
# in this platform is preventive. A permissions boundary, a bucket policy, a
# Gatekeeper constraint and an OIDC trust condition all work by refusing, which
# means that when one of them is bypassed -- a boundary not yet applied to a
# module's role, a policy edited by an identity nobody expected to exist -- the
# bypass is silent. There was no trail in this account, no detector, and no
# alarm; the deny boundary in modules/cicd-identity carefully protected
# CloudTrail, GuardDuty and Config, none of which existed. It was defending
# empty space.
#
# The split with tf/s3_state is deliberate and is the part worth defending:
#
#   the record      -- the bucket and the key -- is created by the bootstrap
#                      stack, applied by a human, and fenced against every
#                      principal this stack can create or become. A trail whose
#                      bucket can be emptied by the role under investigation is
#                      not evidence; it is a log file that goes missing exactly
#                      when it matters.
#
#   the collectors  -- the trail, the detector, the rules -- live here, because
#                      what they watch changes when the platform changes, and
#                      that change should arrive as a reviewed diff and a plan
#                      rather than as somebody's console session.
#
# The cost of that split is that the pipeline can still reconfigure its own
# collectors: narrow the trail's event selectors, point it at a different
# bucket, or disable a detector feature. Its deny boundary refuses deleting the
# trail, stopping it logging, deleting the detector and archiving findings, but
# it cannot refuse UpdateTrail without also refusing to create the trail in the
# first place -- which is how the previous deny boundary ended up protecting
# nothing. So the honest claim is narrow: detection here cannot be switched off
# quietly, and the history up to the moment somebody tries is not editable by
# anybody in this account.
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# The bootstrap stack's key, by alias. Resolved to the key ARN here rather than
# handed to CloudTrail as an alias, because the trail reports its key back as an
# ARN and a trail configured with an alias shows a diff on every plan.
data "aws_kms_alias" "evidence" {
  name = var.evidence_key_alias
}

locals {
  trail_name = "${var.name}-trail"

  tags = merge(var.tags, { Component = "detection" })

  # GuardDuty's own feature names, kept inside the module. The variable that
  # drives them is five booleans named after what they watch, so that a caller
  # choosing what to pay for does not have to know GuardDuty's vocabulary, and
  # so that a renamed upstream feature is a change here rather than a change at
  # every call site.
  detector_features = {
    S3_DATA_EVENTS         = var.detector_protections.object_access
    EKS_AUDIT_LOGS         = var.detector_protections.cluster_audit
    EBS_MALWARE_PROTECTION = var.detector_protections.volume_malware
    RUNTIME_MONITORING     = var.detector_protections.node_runtime
    LAMBDA_NETWORK_LOGS    = var.detector_protections.function_network
  }

  # API calls that mean a control has been removed rather than used. None of
  # these appears in a normal apply of this platform, with one exception noted
  # in the rule below.
  tamper_event_names = [
    "StopLogging",
    "DeleteTrail",
    "PutEventSelectors",
    "UpdateTrail",
    "DeleteDetector",
    "UpdateDetector",
    "ArchiveFindings",
    "DeletePublishingDestination",
    "StopConfigurationRecorder",
    "DeleteConfigurationRecorder",
    "DeleteDeliveryChannel",
    "ScheduleKeyDeletion",
    "DisableKey",
    "PutKeyPolicy",
  ]

  # The escalation chain from modules/cicd-identity, as event names. A
  # successful CreateRole here is routine; a successful DeleteRolePermissionsBoundary
  # or CreateAccessKey is not possible under the boundary, which is precisely
  # why an event saying one happened is worth waking somebody for.
  escalation_event_names = [
    "CreateRole",
    "AttachRolePolicy",
    "PutRolePolicy",
    "PutRolePermissionsBoundary",
    "DeleteRolePermissionsBoundary",
    "CreatePolicyVersion",
    "SetDefaultPolicyVersion",
    "UpdateAssumeRolePolicy",
    "CreateUser",
    "CreateAccessKey",
    "CreateLoginProfile",
    "CreateSAMLProvider",
    "UpdateOpenIDConnectProviderThumbprint",
  ]
}

# ---------------------------------------------------------------------------
# The trail
# ---------------------------------------------------------------------------

# An account trail, not an organisation trail.
#
# An organisation trail is the better answer and it is not available here:
# there is no AWS Organization, each environment is a standalone account (see
# docs/decisions on state per account), and organizations:* is denied to this
# role on purpose. What that costs is real and worth writing down -- with an
# org trail, the member account cannot stop or reconfigure its own trail at all,
# which is the one gap this module cannot close from inside the account it is
# watching. If this platform ever gains an Organization, this resource should be
# replaced by a member-account read of the org trail rather than kept alongside
# it; two trails logging the same events bill twice.
resource "aws_cloudtrail" "account" {
  name                          = local.trail_name
  s3_bucket_name                = var.evidence_bucket_name
  kms_key_id                    = data.aws_kms_alias.evidence.target_key_arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_logging                = true

  # Hash-chained digest files, so a modified or removed log file is detectable
  # rather than merely unlikely. It is the control that makes the bucket policy
  # falsifiable: without it, "nobody tampered with the trail" rests entirely on
  # the policy having been correct the whole time.
  enable_log_file_validation = true

  # Management events, both read and write. Reads are included because the
  # reconnaissance half of an intrusion is all reads -- ListRoles,
  # GetPolicyVersion, DescribeInstances -- and they are the cheapest events
  # CloudTrail has.
  advanced_event_selector {
    name = "Management events"

    field_selector {
      field  = "eventCategory"
      equals = ["Management"]
    }
  }

  # S3 object-level events, excluding this trail's own bucket.
  #
  # The exclusion is not tidiness: every log file CloudTrail delivers is a
  # PutObject, which is itself a data event, which produces another log file.
  # Left in, the trail generates its own traffic and bills for it.
  dynamic "advanced_event_selector" {
    for_each = var.object_level_s3_events ? [1] : []

    content {
      name = "S3 object access, except the trail's own bucket"

      field_selector {
        field  = "eventCategory"
        equals = ["Data"]
      }

      field_selector {
        field  = "resources.type"
        equals = ["AWS::S3::Object"]
      }

      field_selector {
        field           = "resources.ARN"
        not_starts_with = ["arn:aws:s3:::${var.evidence_bucket_name}/"]
      }
    }
  }

  dynamic "advanced_event_selector" {
    for_each = var.lambda_invocation_events ? [1] : []

    content {
      name = "Lambda invocations"

      field_selector {
        field  = "eventCategory"
        equals = ["Data"]
      }

      field_selector {
        field  = "resources.type"
        equals = ["AWS::Lambda::Function"]
      }
    }
  }

  tags = local.tags
}

# Deliberately no CloudWatch Logs destination for this trail.
#
# It would make management events queryable with Logs Insights and alarmable
# with metric filters, which is genuinely useful, and it bills per GB ingested
# for *everything the trail logs* -- including the S3 data events above, which
# are the high-volume part and the reason the trail exists. There is no way to
# send only management events to Logs without a second trail, and a second trail
# is charged per event. So the alarms below come from EventBridge, which reads
# the same events, costs nothing, and cannot query history. The accepted
# consequence: investigating something that already happened means Athena over
# the bucket, written up in ON-CALL.md rather than available as a dashboard.

# ---------------------------------------------------------------------------
# GuardDuty
# ---------------------------------------------------------------------------

resource "aws_guardduty_detector" "this" {
  enable = true

  # Fifteen minutes rather than six hours. The publishing frequency only affects
  # updates to existing findings, not new ones, but during an incident the
  # difference is whether the console tells you what is still happening.
  finding_publishing_frequency = "FIFTEEN_MINUTES"

  tags = local.tags
}

# Features are separate resources rather than the detector's deprecated
# `datasources` block: the block cannot express runtime monitoring at all, and
# mixing the two makes the provider fight itself.
#
# Disabled features are written out explicitly as DISABLED rather than omitted,
# so that the plan for a staging environment says which protections are off
# instead of saying nothing.
resource "aws_guardduty_detector_feature" "this" {
  for_each = local.detector_features

  detector_id = aws_guardduty_detector.this.id
  name        = each.key
  status      = each.value ? "ENABLED" : "DISABLED"

  # Runtime monitoring needs an agent on the nodes. EKS_ADDON_MANAGEMENT lets
  # GuardDuty install and update it as a managed add-on, which is the only
  # version of this that does not end with a DaemonSet nobody owns: EKS Auto
  # Mode's nodes are launched from a launch template this platform does not
  # control, so an agent installed by hand would not survive a node replacement.
  dynamic "additional_configuration" {
    for_each = each.key == "RUNTIME_MONITORING" ? ["EKS_ADDON_MANAGEMENT"] : []

    content {
      name   = additional_configuration.value
      status = each.value ? "ENABLED" : "DISABLED"
    }
  }
}

# AWS Config is deliberately not here.
#
# Saying so explicitly because an omitted detective control looks the same as a
# forgotten one, and because the deny boundary in modules/cicd-identity names
# Config actions -- which would otherwise read as a claim that Config exists.
#
# What it would add that the trail does not: point-in-time configuration state
# and change diffs, which answer "what did this security group look like last
# Tuesday" without reconstructing it from API calls, plus conformance packs as
# continuous compliance checks.
#
# What it costs: 0.003 USD per configuration item recorded and 0.001 per rule
# evaluation. An EKS cluster with Auto Mode replacing nodes, ENIs and volumes
# records configuration items continuously -- a node replacement is dozens of
# items across several resource types -- so on a daily budget of 250 USD in
# production and 60 in staging, a recorder with all supported types and a
# conformance pack is a plausible double-digit monthly line for information this
# platform would consult during an incident and never otherwise. Measured
# against a trail that already answers who did what, it loses.
#
# The decision is reversible and the trigger is written down: if this platform
# acquires a compliance obligation that asks for configuration history, or a
# second environment where drift is not reconstructible from one stack's state,
# Config goes in -- recording changed-items only, not all supported types.

# ---------------------------------------------------------------------------
# Where alarms go
# ---------------------------------------------------------------------------

# A separate topic from the budget alerts in modules/guardrails, on the same
# key. Separate because the two have different audiences and different urgency
# -- a forecast budget notification is a Monday-morning email, a GuardDuty
# high-severity finding is not -- and sharing a topic means sharing a
# subscription, which means the second one trains people to ignore the first.
resource "aws_sns_topic" "alerts" {
  name              = "${var.name}-security-alerts"
  kms_master_key_id = var.alerts_kms_key_arn
  tags              = local.tags
}

data "aws_iam_policy_document" "alerts" {
  statement {
    sid    = "AllowEventBridgeToPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.alerts.arn]

    # Without a source-account condition this topic is a confused deputy: any
    # account's rule could publish into it.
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

resource "aws_sns_topic_subscription" "alerts_email" {
  for_each = toset(var.alert_email_addresses)

  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = each.value

  # An email subscription is created in PendingConfirmation and stays there
  # until a human clicks a link in their inbox. Terraform reports it as created
  # either way, which is worth knowing before trusting this path during an
  # incident.
  lifecycle {
    ignore_changes = [endpoint]
  }
}

# ---------------------------------------------------------------------------
# Rules in this platform's own region
# ---------------------------------------------------------------------------

# Every rule below depends on the trail existing, in a way Terraform cannot see:
# EventBridge delivers "AWS API Call via CloudTrail" events only while the
# account has a trail logging them. A rule created without a trail is syntactically
# valid, matches nothing, and reports no error -- so the dependency is declared
# by hand rather than left to resource ordering.

resource "aws_cloudwatch_event_rule" "detection_tampering" {
  name        = "${var.name}-detection-tampering"
  description = "Somebody stopped, reconfigured or deleted a detective control, or scheduled an evidence key for deletion"

  event_pattern = jsonencode({
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = [
        "cloudtrail.amazonaws.com",
        "guardduty.amazonaws.com",
        "config.amazonaws.com",
        "kms.amazonaws.com",
      ]
      eventName = local.tamper_event_names
    }
  })

  tags       = local.tags
  depends_on = [aws_cloudtrail.account]
}

# UpdateTrail, PutEventSelectors and UpdateDetector are in the pattern although
# the pipeline is allowed to call them, which means a legitimate apply that
# changes the trail or a detector feature raises this alarm. That is the
# intended behaviour and not an oversight: those three calls are the ones the
# deny boundary cannot refuse without refusing to build the trail at all, so an
# alarm is the only control left on them. The noise is bounded -- they fire when
# this module changes, which is rarely -- and a `terraform destroy` of staging
# will set off ScheduleKeyDeletion, which is also correct.
resource "aws_cloudwatch_event_target" "detection_tampering" {
  rule      = aws_cloudwatch_event_rule.detection_tampering.name
  target_id = "sns"
  arn       = aws_sns_topic.alerts.arn
}

resource "aws_cloudwatch_event_rule" "guardduty_findings" {
  name        = "${var.name}-guardduty-findings"
  description = "GuardDuty findings of medium severity and above"

  event_pattern = jsonencode({
    source        = ["aws.guardduty"]
    "detail-type" = ["GuardDuty Finding"]

    # Medium and above. Low-severity findings are dominated by things like
    # port-scan noise against a public endpoint, and a stream that is mostly
    # noise is a stream nobody reads -- they are still in the console and in the
    # findings history, which is where a weekly review looks.
    detail = {
      severity = [{ numeric = [">=", 4] }]
    }
  })

  tags = local.tags
}

resource "aws_cloudwatch_event_target" "guardduty_findings" {
  rule      = aws_cloudwatch_event_rule.guardduty_findings.name
  target_id = "sns"
  arn       = aws_sns_topic.alerts.arn
}

# The pause switch. Both pipeline roles are denied every write to it, so a
# successful one is either an operator stopping deploys during an incident --
# which is exactly when the rest of the team should hear about it -- or an
# identity that should not exist.
resource "aws_cloudwatch_event_rule" "pause_switch_written" {
  count = length(var.guarded_parameter_names) == 0 ? 0 : 1

  name        = "${var.name}-pause-switch-written"
  description = "The deploy pause switch was written or deleted"

  event_pattern = jsonencode({
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["ssm.amazonaws.com"]
      eventName   = ["PutParameter", "DeleteParameter", "DeleteParameters"]
      requestParameters = {
        name = var.guarded_parameter_names
      }
    }
  })

  tags       = local.tags
  depends_on = [aws_cloudtrail.account]
}

resource "aws_cloudwatch_event_target" "pause_switch_written" {
  count = length(var.guarded_parameter_names) == 0 ? 0 : 1

  rule      = aws_cloudwatch_event_rule.pause_switch_written[0].name
  target_id = "sns"
  arn       = aws_sns_topic.alerts.arn
}

# ---------------------------------------------------------------------------
# Rules in us-east-1, where the global services report
# ---------------------------------------------------------------------------

# This section is the reason this module takes a second provider, and the reason
# is a detail that silently breaks most homegrown IAM alarms: IAM, STS and
# Organizations are global services, their CloudTrail events are emitted in
# us-east-1, and EventBridge only sees events in the region they were emitted
# in. A CreateRole alarm created in eu-central-1 is well-formed, deploys
# cleanly, and never fires once.
#
# The trail above already captures these events -- include_global_service_events
# puts them in the bucket -- so this is about alerting, not recording. Nothing
# is missing from the audit history if these rules are removed; what is missing
# is anybody being told.
#
# A second topic rather than cross-region routing: an EventBridge target must be
# in the rule's own region, so the alternatives were a topic here or forwarding
# to the home region's event bus, which needs an IAM role for EventBridge to
# assume. One more topic is less machinery than one more role, and this module
# creating no roles at all is a property worth keeping -- it is the only module
# in the stack that needs no permissions boundary wired into it.
resource "aws_sns_topic" "global_alerts" {
  provider = aws.global_events

  name = "${var.name}-security-alerts-global"

  # No kms_master_key_id, unlike the regional topic, and this is a decision
  # rather than an oversight: the key that topic uses is in this platform's own
  # region and KMS keys are regional, so encrypting this one means a second
  # customer-managed key in us-east-1 at a dollar a month to protect the name of
  # an IAM API call. alias/aws/sns is not an option -- its policy cannot be
  # edited to let EventBridge publish, so the topic would look encrypted and
  # receive nothing. Scanners will flag this; the justification is this comment
  # rather than an inline suppression.
  tags = local.tags
}

data "aws_iam_policy_document" "global_alerts" {
  statement {
    sid    = "AllowEventBridgeToPublish"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }

    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.global_alerts.arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_sns_topic_policy" "global_alerts" {
  provider = aws.global_events

  arn    = aws_sns_topic.global_alerts.arn
  policy = data.aws_iam_policy_document.global_alerts.json
}

resource "aws_sns_topic_subscription" "global_alerts_email" {
  provider = aws.global_events
  for_each = toset(var.alert_email_addresses)

  topic_arn = aws_sns_topic.global_alerts.arn
  protocol  = "email"
  endpoint  = each.value

  lifecycle {
    ignore_changes = [endpoint]
  }
}

# The escalation chain, watched where it is reported.
#
# CreateRole and AttachRolePolicy are in here even though the pipeline calls
# them legitimately on most applies, because the review that produced this
# module was specifically about those two calls being the whole attack: with the
# permissions boundary in place they are refused unless the new role carries it,
# and a *refused* call is also an event -- CloudTrail records AccessDenied, and
# this rule matches it. An alarm that fires on both the legitimate apply and the
# attempted escalation is one somebody has to tune; an alarm that fires on
# neither is one somebody has to apologise for.
resource "aws_cloudwatch_event_rule" "identity_escalation" {
  provider = aws.global_events

  name        = "${var.name}-identity-escalation"
  description = "An IAM call on the privilege-escalation path, successful or refused"

  event_pattern = jsonencode({
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["iam.amazonaws.com"]
      eventName   = local.escalation_event_names
    }
  })

  tags       = local.tags
  depends_on = [aws_cloudtrail.account]
}

resource "aws_cloudwatch_event_target" "identity_escalation" {
  provider = aws.global_events

  rule      = aws_cloudwatch_event_rule.identity_escalation.name
  target_id = "sns"
  arn       = aws_sns_topic.global_alerts.arn
}

# Break-glass use. The role exists so that a human can repair this account when
# the pipeline cannot be trusted; it can edit the permissions boundary, erase
# state history and read the trail. Using it should be an event somebody hears
# about within the hour, not a line somebody finds later.
resource "aws_cloudwatch_event_rule" "break_glass_used" {
  provider = aws.global_events
  count    = var.break_glass_role_arn == null ? 0 : 1

  name        = "${var.name}-break-glass-used"
  description = "Somebody assumed the break-glass administrator role"

  event_pattern = jsonencode({
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["sts.amazonaws.com"]
      eventName   = ["AssumeRole"]
      requestParameters = {
        roleArn = [var.break_glass_role_arn]
      }
    }
  })

  tags       = local.tags
  depends_on = [aws_cloudtrail.account]
}

resource "aws_cloudwatch_event_target" "break_glass_used" {
  provider = aws.global_events
  count    = var.break_glass_role_arn == null ? 0 : 1

  rule      = aws_cloudwatch_event_rule.break_glass_used[0].name
  target_id = "sns"
  arn       = aws_sns_topic.global_alerts.arn
}
