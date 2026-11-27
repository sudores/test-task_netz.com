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
    # 6.x, and not by preference: the two public modules this root composes are
    # pinned to commits behind terraform-aws-vpc v6.9.0 and terraform-aws-eks
    # v21.30.2, and both of those majors require `hashicorp/aws >= 6.x` (6.28
    # and 6.59 respectively). Held at 5.100.0 this root could not even be
    # initialised -- no provider version satisfies `5.100.0` and `>= 6.59.0` at
    # once, so `init` failed at provider selection with "Failed to query
    # available provider packages" before anything was parsed.
    #
    # Of the two halves, the module pins are the researched ones: the call sites
    # in modules/network and modules/cluster are written against v6 and v21
    # input names (isolated_subnets, compute_config, addons), which do not exist
    # in the 5.x/20.x lines. Moving the provider was the change that kept that
    # work; moving the modules back would have discarded it.
    #
    # The one 6.x break this configuration actually hit is the aws_region data
    # source: `.name` is gone, `.region` replaces it. Fixed at the five call
    # sites in modules/.
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.74.0"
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
