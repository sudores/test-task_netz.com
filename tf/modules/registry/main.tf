# ---------------------------------------------------------------------------
# Container registry.
#
# One registry per environment account. Not a shared registry with cross-account
# pulls: a cross-account grant is a standing trust relationship between a
# low-trust environment and a high-trust one, and the thing it buys -- "the
# exact bytes tested in staging run in production" -- is already guaranteed
# without it, because an image digest is a hash of the manifest. Pushing the
# same build to two registries produces the same digest in both.
# ---------------------------------------------------------------------------

locals {
  repository = "${var.name}/${var.app_name}"

  tags = merge(var.tags, { Component = "registry" })
}

resource "aws_ecr_repository" "this" {
  name                 = local.repository
  image_tag_mutability = var.immutable_tags ? "IMMUTABLE" : "MUTABLE"
  force_delete         = false

  image_scanning_configuration {
    # Basic scanning on push. Enhanced scanning below supersedes it when
    # enabled; leaving this on means a repository is never unscanned, whatever
    # the registry-level setting happens to be.
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = var.kms_key_arn == null ? "AES256" : "KMS"
    kms_key         = var.kms_key_arn
  }

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Retention
#
# Every rule here is an expire rule -- ECR has no "keep this" action -- so
# protection is expressed entirely through priority. The documented evaluation
# rule is that an image matching a rule's tagging requirements cannot be expired
# by a rule with a lower priority, which means the release rule at priority 1
# claims release-tagged images and the build rule at priority 3 can then count
# them but never delete them.
#
# WHAT WAS WRONG BEFORE, BECAUSE IT IS THE INTERESTING PART
# A single rule with tagStatus "any" and imageCountMoreThan expires by push
# order and ignores tags completely. It therefore deleted release images and the
# recorded known-good digest along with the build images -- in staging, after
# thirty pushes to main. Both of the platform's recovery claims depended on
# those bytes still existing: scripts/rollback.sh resolves a previously-good
# digest, and a v* tag is only immutable in the sense that it cannot be *moved*,
# which says nothing about the image under it being deleted. "any" also expired
# the cosign signature and attestation artifacts, so an image that survived
# could still have become unverifiable to Ratify.
#
# TAG PREFIXES ARE AND-ED, NOT OR-ED
# tagPrefixList selects images carrying a tag matching *every* prefix listed,
# not any of them. ["v", "sha-"] would therefore mean "images that have both a
# v-tag and a sha-tag" rather than "release or build" -- which is why each rule
# takes exactly one prefix and there are two rules rather than one list.
#
# The prefixes are the pipeline's conventions: deploy.yml pushes
# "sha-${GITHUB_SHA}" and ci.yml adds "v*.*.*" to that same digest at release.
# They are inputs rather than literals so that a change to the pipeline's
# naming is a visible argument change here instead of a silent retention
# behaviour change.
#
# WHAT NOW MATCHES NO RULE, DELIBERATELY
# cosign's signatures and attestations are images too, tagged
# sha256-<digest>.sig and .att. They match neither prefix, so nothing expires
# them. That is the intent: a signature has to outlive the image it signs, or
# Ratify starts refusing a workload that is already running, and the cost is
# kilobytes per build. If it ever stops being negligible the answer is another
# prefix rule with a generous count -- not a tagStatus "any" rule, which is the
# thing this change removed.
#
# Verify before trusting it, since nothing in this repository is executed:
#
#   aws ecr start-lifecycle-policy-preview --repository-name <name>
#   aws ecr get-lifecycle-policy-preview  --repository-name <name>
#
# The preview lists exactly which images the policy would expire, which is the
# only way to be sure a retention policy keeps what the rollback path needs.
# ---------------------------------------------------------------------------

resource "aws_ecr_lifecycle_policy" "this" {
  repository = aws_ecr_repository.this.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Release-tagged images: bounded, but never by the build rule"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = [var.release_tag_prefix]
          countType     = "imageCountMoreThan"
          countNumber   = var.keep_release_images
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Expire untagged images"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = var.untagged_expiry_days
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 3
        description  = "Keep the most recent build-tagged images, expire the rest"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = [var.build_tag_prefix]
          countType     = "imageCountMoreThan"
          countNumber   = var.keep_last_images
        }
        action = { type = "expire" }
      },
    ]
  })
}

data "aws_iam_policy_document" "repository" {
  count = length(var.allow_pull_principal_arns) == 0 ? 0 : 1

  statement {
    sid    = "AllowCrossAccountPull"
    effect = "Allow"

    principals {
      type        = "AWS"
      identifiers = var.allow_pull_principal_arns
    }

    # Pull only. No PutImage, ever: a principal that can push to the registry a
    # cluster trusts can replace a verified image with its own.
    actions = [
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:BatchCheckLayerAvailability",
    ]
  }
}

resource "aws_ecr_repository_policy" "this" {
  count = length(var.allow_pull_principal_arns) == 0 ? 0 : 1

  repository = aws_ecr_repository.this.name
  policy     = data.aws_iam_policy_document.repository[0].json
}

resource "aws_ecr_registry_scanning_configuration" "this" {
  count = var.enable_enhanced_scanning ? 1 : 0

  scan_type = "ENHANCED"

  rule {
    # Continuous rescanning: a CVE published after the image was built is
    # exactly the case a build-time-only scan cannot catch, and the one most
    # likely to matter for something that has been running for months.
    scan_frequency = "CONTINUOUS_SCAN"

    repository_filter {
      filter      = "*"
      filter_type = "WILDCARD"
    }
  }
}
