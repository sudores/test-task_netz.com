# ---------------------------------------------------------------------------
# Provider configuration lives in HCL, not behind variables. Credentials and
# region come from the environment that CI establishes (OIDC role + AWS_REGION),
# so there is nothing here to parameterise per environment.
# ---------------------------------------------------------------------------

# Identity-only instance. Its sole purpose is to read who we are without
# creating a cycle: the default provider's default_tags depend on the derived
# environment, which depends on this read. Terraform's dependency cycle is per
# provider *configuration*, not per provider *type*, so a second instance
# breaks it -- see hashicorp/terraform-provider-aws#28772 and
# docs/decisions/0003-default-tags-via-alias.md.
#
# It carries no default_tags and must never gain a dependency of its own.
provider "aws" {
  alias = "identity"
}

# Lives here, next to the provider that exists for it, rather than in main.tf:
# this read is part of how the providers are configured, not part of the wiring.
data "aws_caller_identity" "current" {
  provider = aws.identity
}

# The default instance. Every module inherits it implicitly, which is what makes
# the identity alias above safe: aliased providers are not inherited by child
# modules, so keeping the identity reads in the root means no module has to be
# passed a provider in order to know who it is.
provider "aws" {
  default_tags {
    # Written here rather than hoisted into a local, because this is the only
    # place these tags are used.
    #
    # Deliberately absent: a Repo tag. It would be a third copy of a string
    # that already lives in the two modules that genuinely need it, and no one
    # queries infrastructure by repository.
    #
    # Also deliberately absent: the deploying commit SHA. It changes on every
    # pipeline run, so including it would rewrite the tags of every resource in
    # the account on every deploy -- a plan full of noise, which trains people
    # to skim plans. Provenance belongs on the artifact (cosign attestations),
    # not on the VPC.
    tags = {
      Project     = local.prefix
      Environment = local.env
      ManagedBy   = "terraform"
    }
  }
}

# The one place this stack pins a region in configuration rather than taking it
# from the environment, and it is not a choice: IAM, STS and Organizations are
# global services whose CloudTrail events are delivered to EventBridge in
# us-east-1 and nowhere else. An alarm on CreateRole or on AssumeRole against
# the break-glass role has to be created there or it never fires -- it deploys
# cleanly, matches nothing, and reports no error, which is the worst way for a
# detective control to be wrong.
#
# This is the only provider configuration passed explicitly to a module
# (modules/detection, which declares it as a configuration_alias). Everything
# else still inherits the default instance.
provider "aws" {
  alias  = "us_east_1"
  region = "us-east-1"

  # Repeated rather than shared, because default_tags cannot be: they are part
  # of a provider configuration and there is no inheritance between instances.
  default_tags {
    tags = {
      Project     = local.prefix
      Environment = local.env
      ManagedBy   = "terraform"
    }
  }
}

provider "cloudflare" {
  # CLOUDFLARE_API_TOKEN is injected by CI from AWS Secrets Manager. The token is
  # scoped to DNS edits on the single zone this stack manages.
}

# Cluster credentials come from the AWS CLI token helper, not from a
# data.aws_eks_cluster_auth token: that token would be written into state, where
# it is both a credential at rest and stale within fifteen minutes.
#
# Known limitation, stated rather than hidden: host and CA come from the cluster
# module's outputs, which are unknown before the cluster exists, so a
# from-scratch apply is two-phase (see README "Bootstrapping"). That limitation
# is the strongest argument for splitting cluster and add-ons into separate
# states, and it is recorded as a cost of the single-stack decision.
provider "helm" {
  kubernetes {
    host                   = module.cluster.api_endpoint
    cluster_ca_certificate = base64decode(module.cluster.certificate_authority_data)

    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", local.name, "--output", "json"]
    }
  }
}

# ---------------------------------------------------------------------------
# Partial backend configuration. Every value that differs per environment is
# supplied at init time:
#
#   terraform -chdir=tf init -reconfigure -lockfile=readonly \
#     -backend-config=envs/main/main.hcl
#
# The block is empty on purpose and cannot be otherwise: backend configuration
# accepts no interpolation at all -- no variables, no locals, no module outputs.
# That single grammar rule is why this repo has one stack re-initialised per
# environment rather than a root module per environment, and why environment
# identity is derived from credentials instead of being passed in (see
# main.tf). State lives in the account it describes, so this file needs no
# assume_role and another environment's credentials cannot reach it at all --
# see docs/decisions/0004-state-in-each-account.md.
#
# Locking is S3-native (`use_lockfile` in the env files). There is no DynamoDB
# table: `dynamodb_table` has been deprecated since Terraform 1.11.
#
# NEVER pass -migrate-state or -force-copy. With one root and per-env backends
# they would copy one environment's state onto the other environment's key.
# Neither flag appears anywhere in this repo, and CI does not accept them.
# ---------------------------------------------------------------------------
terraform {
  backend "s3" {}
}
