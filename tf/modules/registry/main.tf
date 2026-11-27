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

resource "aws_ecr_lifecycle_policy" "this" {
  repository = aws_ecr_repository.this.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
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
        rulePriority = 2
        description  = "Keep the most recent tagged images, expire the rest"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = var.keep_last_images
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
