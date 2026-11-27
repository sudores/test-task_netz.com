# 0006 — Root orchestrates, modules own resources

**Status:** accepted · **Date:** 2026-11-27

## Context

Three ways to organise this were on the table: a fat root calling public registry modules directly,
a module per AWS resource type, or a module per capability that hides how it is built.

## Decision

The root (`tf/`) holds **no resources**. It declares which account is which, what the platform is
called, and which module feeds which. Every resource lives in a module under `tf/modules/`, and each
module wraps its implementation behind a narrow interface:

- `variables.tf` is the contract — typed, with `validation` at the boundary, phrased in platform
  terms (`node_groups`, `waf_enabled`, `single_nat_gateway`), never in upstream-module terms.
- `outputs.tf` exposes what callers legitimately need, not a pass-through of the wrapped module's
  output surface.
- Whether a module is built from a pinned public module (`terraform-aws-vpc`, `terraform-aws-eks`)
  or from raw resources is **invisible to the root**.

Corollaries, which are the part that actually keeps it honest:

- Anything a module can derive, it derives. The bucket name comes from the platform name and the
  account id; the OIDC issuer comes from the provider ARN that already contains it; the state role
  ARN comes from the account id plus the naming convention. A caller that composes a name is a
  caller that can compose a different one next time.
- Anything that does not vary per environment is a module **default**, not a root value. What
  appears at a call site is only what is genuinely specific to this platform.
- A value used by two modules — the platform pool's taint — lives at the root, because that is the
  lowest common ancestor. A literal duplicated in two modules is a literal that eventually disagrees
  with itself.

## Consequences

Good:

- Upstream is swappable. Replacing `terraform-aws-eks` with hand-written resources, or bumping it
  across a major version, touches one module and no orchestration.
- Bad input fails at plan with a readable message instead of mid-apply with an AWS API error.
- The root reads as a wiring diagram you can audit in one screen, which is the thing a reviewer
  actually wants to check.

Costs:

- More code than calling registry modules from the root, and one more layer to read when chasing a
  value from the root to a resource.
- A module's interface can lag what the upstream module newly supports, because exposing it is a
  deliberate act rather than a pass-through.

## Alternatives considered

| Option | Why not |
| --- | --- |
| A module per resource type (`modules/eks`, `modules/ecr`, `modules/iam`) | a wrapper with no decisions in it only adds plumbing: an input and an output per value, and it still ends up in one state. A module earns its boundary by holding an opinion |
| Root calls public modules directly | the upstream module's interface becomes our interface, so a major version bump edits the root, and every call site has to know upstream's vocabulary |
| One module per environment | the drift problem from [0001](0001-one-stack-env-from-credentials.md) wearing a different hat |
