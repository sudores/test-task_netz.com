# 0005 — A registry per account, not a shared one

**Status:** accepted · **Date:** 2026-11-27

## Context

The brief asks us to choose: "Shared ECR with prod, or separate — justify."

The usual argument for a shared registry is that it guarantees the bytes tested in staging are the
bytes that run in production. That argument is weaker than it sounds.

## Decision

One ECR repository per environment, in that environment's own account, created by the same stack.
No cross-account pull grant. CI assumes each environment's role and pushes the **same build** to each
registry.

The repository path deliberately excludes the environment (`zenith/checkout` in both accounts), or an
image reference would change when it is promoted.

## Why the shared-registry argument does not hold

An image digest is a hash of the manifest. Pushing the same build to two registries produces the
**same digest in both**, so digest-pinned promotion keeps its guarantee without sharing anything. The
property comes from content addressing, not from a shared bucket of bytes.

What a shared registry does add is a standing trust relationship from a low-trust environment into a
high-trust one. Staging is where unreviewed code lands first; giving it a permanent credential
against the production registry — even read-only — is a path from the weaker environment into the
stronger one that exists all the time, not just at deploy time.

## Consequences

Good:

- No cross-account IAM anywhere in the delivery path. The deploy role in each account can push to one
  repository in that account and nothing else.
- An environment can be deleted or rebuilt without touching the other.

Costs:

- **The image is uploaded twice.** Layers are deduplicated per registry, so the second push costs
  pipeline time and egress. A rollout-sized image makes this seconds, not minutes, but it is real.
- Two lifecycle policies and two scanning configurations to keep in step. Both are module defaults
  here, so they are the same by construction rather than by discipline.
- A promotion must verify the digest exists in the **target** registry, which the pipeline does
  explicitly rather than assuming a shared registry made it true.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Shared production registry, staging pulls cross-account | the standing low-to-high trust described above, for a guarantee the digest already provides |
| Shared registry in a third "artifacts" account | removes the low-to-high direction, adds a third account both environments must trust, and makes the artifact account a single point of failure for every deploy |
| ECR replication | solves the wrong problem: replication is for regions, and cross-account replication still needs a registry policy, i.e. the standing grant again |
