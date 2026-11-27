# 0004 — Terraform state in each environment's own account

**Status:** accepted · **Date:** 2026-11-27

## Context

Two credible guidance documents disagree:

- [AWS Prescriptive Guidance](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/backend.html)
  puts each environment's state bucket **in that environment's own account**, with a separate backend
  per environment, `use_lockfile = true`, and CloudTrail tying backend access to identities.
- [HashiCorp's S3 backend documentation](https://developer.hashicorp.com/terraform/language/backend/s3)
  describes a dedicated **administrative account** holding every environment's state, with each
  workload account exposing a role the admin account assumes.

This platform spans two accounts, so the choice is load-bearing rather than cosmetic.

## Decision

AWS's shape: **one state bucket per account, in the account it describes.** No separate state
account, no cross-account roles, no `assume_role` in any backend file.

`tf/s3_state` creates, in whichever account it is applied to: a versioned, object-locked state
bucket encrypted with a customer-managed key, its access-log bucket, and the policies that keep both
private. The bucket name is derived from the account id and region
(`zenith-tfstate-<account>-<region>`), so nothing has to tell it which environment it is in — the
credentials already decide. It is applied **once per account**, by a human.

It is deliberately *not* a module. It is composed with nothing: it exists to break the cycle where
CI needs a state bucket in order to run and a state bucket needs CI in order to exist. Packaging a
one-shot bootstrap as a reusable module would only disguise what it is, and invite someone to call
it from the platform stack — which is exactly the cycle.

## Why this one

The deciding argument is that it removes a trust hub rather than creating one. A central state
account must be assumable from both environments, which makes it a single account that can reach
every environment's state. Compromise it and both environments are compromised; a mistake in one of
its role policies is a mistake in both.

It also makes the state↔environment binding **inherent instead of configured**. With a central
account, cross-wiring a backend file with the wrong credentials is caught by a trust policy and a
prefix condition — things somebody has to write correctly and keep correct. With state in-account,
staging credentials simply cannot reach production's bucket: different account, no grant, nothing to
misconfigure. `init` fails on AccessDenied before a single resource is read.

And it simplifies the delivery path. The Terraform exec role already lives in the account, so:

- no `assume_role` in the backend configuration,
- no role-chaining step before every plan,
- one fewer thing to debug when a pipeline cannot reach its state.

## Consequences

Good:

- No account can read or write another's state, by construction.
- Deleting an environment deletes exactly that environment, state included.
- The backend files are four lines of location and nothing else.

Costs, accepted knowingly:

- **The blast radius of an account now includes its own state.** A compromised production account
  owns the record of what production is, and can rewrite what the pipeline believes exists. This is
  the real price of AWS's recommendation and the central-account pattern's genuine advantage.
  What is implemented against it: versioning plus Object Lock in GOVERNANCE mode, so a state version
  cannot be deleted inside the retention window even by an administrator; a deny in the exec role's
  boundary covering `s3:DeleteObjectVersion`, `s3:BypassGovernanceRetention` and every
  bucket-configuration action on `*-tfstate-*`, so the pipeline can read and write state but not
  weaken or erase its history; and an optional principal fence in the bucket policy itself.
  What is **not** implemented, and would be next: a periodic `terraform state pull` into an archive
  outside the account, which is the only thing that genuinely survives account compromise.
- **No single place to audit or back up.** Two buckets, two keys, two sets of access logs — and
  twice as many places to notice a misconfiguration. Mitigated by both being created by the same
  module with the same defaults, so they differ only in account id.
- **Region loss takes the state with it.** Cross-region replication is not configured; it is listed
  in the README's register rather than claimed.
- **Bootstrap runs twice**, once per account, by a human. That is one more manual step than a single
  central bootstrap, and the module's derivation means neither run needs to know which environment
  it is.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Dedicated state account (HashiCorp's pattern) | one account assumable from both environments is one account whose compromise is both environments'; the binding between state and environment becomes configuration to maintain rather than a property of where the bucket lives |
| State in the management/org account | the same trust hub, attached to the account that can also create accounts and change SCPs — strictly worse |
| Terraform Cloud / HCP | removes the bootstrap problem entirely, and puts a third party in the trust path and the budget |

## Revisit when

A third environment appears and the duplicated bootstrap starts being skipped, or when an auditor
asks for one place to review state access — at which point the honest answer is a read-only
aggregation of both buckets' logs, not moving the state.
