# 0003 — `default_tags` through an aliased identity provider

**Status:** accepted, pending verification · **Date:** 2026-11-27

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

## Verification status — read this before relying on it

**This is not yet proven on our versions.** The issue it works around is four years old and the
behaviour may have changed in either direction. It is testable without an AWS account, because
Terraform builds and cycle-checks the graph before executing anything: a ~15-line harness with dummy
keys either prints `Cycle: provider["aws"] → …`, which kills the pattern, or proceeds to fail on the
STS call, which proves the graph is acyclic. That harness is audit tier **T4** in the README and has
not been run.

**Fallback if it fails:** CI exports `TF_WORKSPACE`, so `local.env = terraform.workspace` is known at
parse time and no provider is involved. Credentials then become the *verifier* rather than the
source: a `check` block asserts that the workspace matches the authenticated account. It is a weaker
story — the environment becomes a claim CI makes — but it is honest about which direction the
guarantee runs, and the plan output gains a visible environment name.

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
