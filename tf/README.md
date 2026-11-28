# The platform stack

One root configuration, applied once per environment against that environment's
own account and its own state. The environment is never passed in — it is
derived from the credentials the run holds
([0001](../docs/decisions/0001-one-stack-env-from-credentials.md)).

This file documents the one operational detail that does not fit in a comment:
**a from-scratch apply is two-phase.** For the layout, the interlocks and the
`init`/`plan`/`apply` invocations, see the root [`README.md`](../README.md) and
[`envs/README.md`](envs/README.md).

## Why the first apply is two-phase

`providers.tf` configures the `helm` provider from the cluster module's outputs:

```hcl
provider "helm" {
  kubernetes {
    host                   = module.cluster.api_endpoint
    cluster_ca_certificate = base64decode(module.cluster.certificate_authority_data)
    ...
  }
}
```

Terraform resolves provider configuration **before** it walks the graph, so
those two values have to be known at that point. On an empty account they are
not: the cluster does not exist, so the attributes are unknown, and the `helm`
provider cannot be configured. The two `helm_release` resources in
`module.gitops` are therefore unreachable on a first run — not because of
ordering inside the graph, which Terraform would handle, but because provider
configuration happens outside it.

This is a property of putting the cluster and the things installed into it in
one state. It is the single strongest argument for splitting them, and it is
recorded as an accepted cost of the one-stack decision rather than presented as
a surprise.

## The sequence

```bash
# Phase 1 — the control plane and its node group. Everything the helm provider
# needs in order to be configurable at all.
terraform -chdir=tf apply -target=module.cluster

# Phase 2 — the whole stack, including argo-cd and the root application.
terraform -chdir=tf apply
```

Both runs use the same backend and the same credentials; phase 2 is a normal
full apply, not a continuation, and it is what every subsequent run looks like.
`-target` appears here and nowhere else — it is a bootstrap tool, and a
`-target` in routine use means the configuration has a dependency problem
somebody is working around.

Only the *first* apply into an empty account needs this. Once the cluster is in
state, the provider configures from state and a single `apply` is enough.

## The step that will actually stop you

`endpoint_public_access` defaults to **false** in
[`modules/cluster`](modules/cluster/variables.tf), with no override wired in the
root. So after phase 1 succeeds, the Kubernetes API has no public endpoint, and
phase 2 runs from a GitHub-hosted runner that is not in the VPC. The `helm`
provider is now configurable and cannot connect.

That is deliberate — the alternative default is an API server open to
`0.0.0.0/0`, which is the finding this repository's Trivy configuration exists
to talk about — but it means **a from-scratch apply cannot complete from CI as
committed.** The access paths, with their costs, are in
[`modules/cluster/README.md`](modules/cluster/README.md); the ephemeral in-VPC
executor is the preferred one and is also what would fix the break-glass
procedure, which needs the same reachability.

Stated plainly because it is easy to read the two-phase sequence above as the
whole story: phase 1 works from anywhere, phase 2 needs a path to the API.

## What is not two-phase, and looks like it

Two other things in this stack are deferred to a second apply, for unrelated
reasons. They are listed here so the three are not confused with one another:

- **`origin_hostname` on `module.edge`** is never passed, so the DNS records,
  the SaaS fallback origin and the merchant custom hostname are all skipped.
  The ALB that would supply it does not exist until ArgoCD reconciles the
  Ingress, which happens *after* this stack runs. Either pass it on a later
  apply or let external-dns own those records from inside the cluster
  ([`modules/edge/variables.tf`](modules/edge/variables.tf)).
- **Secret material.** `module.secrets` creates Secrets Manager *containers*
  and never an `aws_secretsmanager_secret_version`, so nothing sensitive
  reaches the configuration, the plan or the state. Values are written
  out-of-band once, and a rebuilt platform has a `SecretStore`, an
  `ExternalSecret` and nothing behind them until that happens.

Neither is a provider-configuration problem, and neither is fixed by `-target`.
