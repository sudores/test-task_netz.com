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
