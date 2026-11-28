# 0003 — `default_tags` through an aliased identity provider

**Status:** accepted, **verified** 2026-11-28 · **Date:** 2026-11-27

## Context

Environment identity is derived from `data.aws_caller_identity` ([0001](0001-one-stack-env-from-credentials.md)),
and `default_tags` should carry `Environment`. That is a dependency cycle: the provider's
configuration would depend on a data source that the same provider must be configured to read.
It is a known shape, reported as
[hashicorp/terraform-provider-aws#28772](https://github.com/hashicorp/terraform-provider-aws/issues/28772) —
a provider must be configured before anything can use it, so a data source cannot also feed that
configuration.

## Decision

Terraform's cycle is per provider **configuration**, not per provider **type**, so a second instance
breaks it:

```hcl
provider "aws" { alias = "identity" }                      # no default_tags, no dependencies
data "aws_caller_identity" "current" { provider = aws.identity }
provider "aws" { default_tags { tags = { Environment = local.env, ... } } }
```

The graph becomes `aws.identity → caller_identity → locals → aws(default) → modules`.

[Aliased providers are not inherited by child modules](https://developer.hashicorp.com/terraform/language/modules/develop/providers),
which is precisely why the identity read stays in the root: modules only ever need the default
provider, so no module is passed a provider explicitly. That falls out of "the root orchestrates"
for free ([0006](0006-interface-wrapper-modules.md)).

## Verification status — proven on our versions

**Verified 2026-11-28, and it is acyclic.** This section used to say the pattern was unproven, that
the issue it works around is four years old and the behaviour might have changed in either
direction, and that a ~15-line dummy-credential harness would settle it by either printing
`Cycle: provider["aws"] → …` or proceeding past the graph check.

The harness was never needed. A full `terraform plan` against the staging account reads every data
source, builds the graph and reports `Plan: 149 to add, 0 to change, 0 to destroy` with **no
`Cycle:` error anywhere in the output** — recorded in [`docs/plan/`](../plan/). That is a stronger
result than the harness would have given, because it exercises the real provider set at the real
pinned versions rather than a reduced copy of the pattern.

So the claim this record rests on holds: the cycle is per provider **configuration**, not per
provider **type**, and an aliased identity provider with no `default_tags` breaks it.

**The fallback is therefore not shipped**, and is kept here only as the design that would have been
needed: CI exports `TF_WORKSPACE`, `local.env = terraform.workspace` is known at parse time, no
provider is involved, and a `check` block demotes credentials to verifier by asserting the workspace
matches the authenticated account. It is a weaker story — the environment becomes a claim CI makes
rather than a fact about the credentials — and nothing in the repository uses it.

## Consequences

- `default_tags` only covers what **Terraform** creates. ALBs made by the ingress controller, EBS
  volumes made by the CSI driver, and Auto Mode's nodes and ENIs are created by in-cluster
  controllers and need their own tagging. `default_tags` is therefore never a complete
  cost-allocation story on EKS, and `COST_NOTES.md` says so.
- The identity provider instance must never gain a dependency of its own. That is a comment in
  `providers.tf` and the first thing to check if a cycle appears later.

## Alternatives considered

| Option | Why not |
| --- | --- |
| `TF_WORKSPACE` from CI | the documented fallback above; demotes identity from derived fact to CI claim |
| Thread `tags` explicitly to every resource | no cycle at all, works identically under plan/destroy/refresh, and avoids `default_tags`' own pain (perpetual diffs when a resource sets the same key) — but every future resource must remember, so the guard becomes a policy check on the plan |
| Drop the `Environment` tag | cheapest, and it gives up per-environment cost allocation in a two-account platform where that is most of the point |
