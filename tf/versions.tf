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
    # No 6.x schema break actually bit this configuration: both roots validate
    # clean. docs/supply-chain-pins.md predicted one -- "6.x renames
    # data.aws_region.name to .region" -- and that is not what 6.x did. Read out
    # of the pinned provider's own schema, `name` is still there and still a
    # string, marked deprecated, alongside the `region` attribute that replaces
    # it. So the five call sites in modules/ moved to `.region` to stop carrying
    # a deprecation, not because they would otherwise have failed. The two in
    # s3_state/ moved with them, and the value is identical, which matters there
    # because the state bucket's name is built from it.
    #
    # Worth knowing rather than discovering: `id` on that data source is
    # deprecated in 6.x too, and nothing here reads it.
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
