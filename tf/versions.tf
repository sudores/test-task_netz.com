# ---------------------------------------------------------------------------
# Terraform itself is treated as a build artifact: the version is pinned
# exactly, providers are pinned exactly, and .terraform.lock.hcl carries the
# provider hashes. CI runs `init -lockfile=readonly`, so a provider that does
# not match the committed hashes fails the pipeline rather than being accepted.
#
# Division of labour: exact pins live here at the root; internal modules declare
# compatible *ranges*, because a module that pins exactly cannot be composed.
# ---------------------------------------------------------------------------
terraform {
  required_version = "= 1.11.4"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }

    cloudflare = {
      source  = "cloudflare/cloudflare"
      version = "= 5.29.0"
    }

    # Deliberately 2.x. The 3.x line reworked provider configuration and the
    # release value syntax; staying on the last 2.x keeps a known-good schema
    # until that migration is tested against a throwaway cluster. Recorded with
    # a date in docs/supply-chain-pins.md so it is a decision, not drift.
    helm = {
      source  = "hashicorp/helm"
      version = "= 2.17.0"
    }
  }
}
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

# The default instance. Every module inherits it implicitly, which is what makes
# the alias above safe: aliased providers are not inherited by child modules, so
# keeping the identity reads in the root means no module ever needs to be passed
# a provider explicitly.
provider "aws" {
  default_tags {
    tags = local.tags
  }
}

provider "cloudflare" {
  # CLOUDFLARE_API_TOKEN is injected by CI from AWS Secrets Manager. The token is
  # scoped to the single zone this stack manages.
}
