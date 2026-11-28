# 0011 — The workload ships as a kustomize overlay, and that is interim

**Status:** accepted, interim — superseded by a unified chart once there is a second workload
**Date:** 2026-11-28

## Context

The platform deploys two different kinds of thing through two different mechanisms, and until now
only one of them had a decision record.

**Platform add-ons** are pinned upstream Helm charts, listed in `charts/platform/values.yaml` and
rendered one `Application` each by
[`platform-applications.yaml`](../../charts/platform/templates/platform-applications.yaml):
Gatekeeper, Ratify, External Secrets, Argo Rollouts, trivy-operator, the VictoriaMetrics stack, the
OTel collector. Chart, version, publisher and values in one block.

**Our own workload** is not a chart at all. It is a kustomize base plus a per-environment overlay
under `gitops/apps/checkout/`, deployed by the `workloads` ApplicationSet, which generates one
`Application` per entry in `workloads.tiers` pointing at `<basePath>/overlays/<environment>`.

Nobody chose kustomize over Helm here on its merits. It fell out of the promotion mechanism, and
this record exists because an undocumented split is indistinguishable from an accident.

## Why the current shape exists

`scripts/gitops-set-image.sh` rewrites exactly three values in the overlay's `kustomization.yaml`
and nothing else in the repository:

- `images[0].newName` — the registry, which differs per account
- `images[0].digest` — the thing being promoted
- the `IMAGE_DIGEST` literal in `configMapGenerator[0]` — so `/version` can report what the manifest
  claims is running, which is what the health gate checks

The second and third are the same digest written twice, and the duplication is load-bearing. A
generated ConfigMap's name carries a hash of its contents, so changing the digest changes the pod
template even when nothing else in the `Rollout` moved. Without it, a deploy of the same manifest
with a different digest would restart nothing: ArgoCD would sync, report Healthy, and the old bytes
would keep serving. kustomize's `images:` transformer and `configMapGenerator` give that behaviour
for free, which is the entire reason the workload is shaped this way.

That is a mechanism argument, not a design one. It explains the file; it does not justify a platform
with two deployment idioms.

## Decision

**Treat the kustomize overlay as the interim form, and converge on one chart for everything the
platform deploys — our workloads included.**

Interim, specifically, in these ways:

- **It is a single-tenant structure wearing a multi-tenant interface.** `workloads.tiers` has one
  entry, `checkout`, and the ApplicationSet's list generator exists for tiers that do not exist yet.
  A second merchant tier today means a second directory tree that differs from the first in ways
  review cannot see — which is the exact failure the generator was introduced to prevent, displaced
  one level down from the `Application` into the overlay.
- **Per-environment difference is expressed by copying.** `overlays/staging` and `overlays/prod`
  hold the same four resources and diverge in replica count, hostnames, tenancy lists and the
  secret store. Nothing asserts they have the same shape, so a patch added to one and forgotten in
  the other is a silent environment skew. A chart would make that difference a values diff.
- **Two of the overlay's couplings are positional and unchecked.** The pipeline addresses
  `images[0]` and `configMapGenerator[0]` by index, so inserting an entry above either silently
  redirects a deploy, which then reports success and changes nothing. Both files carry a comment
  saying so. A comment is not a constraint.
- **The tenancy lists cannot be derived from the Ingress they must match.** `SHARED_HOSTS` has to
  agree character for character with `ingress.yaml`'s hosts, and a `configMapGenerator` cannot read
  another resource. A mismatch is not a startup failure — it is `403` on every checkout through the
  mistyped host. In a chart both come from one value.

## What the unified chart has to replicate

Not a rewrite to start lightly, because three behaviours above are easy to lose silently:

1. **Digest change must change the pod template.** Helm's equivalent is a checksum annotation on the
   pod template derived from the digest. It must be *verified*, not assumed: losing it produces a
   deploy that reports success and runs the previous image, which is the worst failure in this list
   because every gate stays green.
2. **The pipeline's write must stay one file, one script, path-allow-listed.** Today the promotion
   surface is three values in one `kustomization.yaml`, and `scripts/lib.sh` refuses any path outside
   the overlay allow-list. A chart moves that to a values file; the allow-list has to move with it in
   the same change, or the bypass actor documented in
   [`deploy.yml`](../../.github/workflows/deploy.yml) widens from one file to the chart.
3. **Rollouts must keep owning `/spec/replicas`.** The `ignoreDifferences` entry on the
   ApplicationSet template is what stops ArgoCD resetting the replica count mid-canary and
   restarting the progression on every reconcile.

The migration also has to decide whether the workload chart lives in this repository (ArgoCD syncs a
chart from a Git path, which keeps the promotion write local) or is published to a registry (which
versions it, and moves the promotion write to a chart version instead of a digest — a different
promotion model, and a bigger change than it sounds).

## Alternatives considered

**Keep both idioms permanently.** Defensible, and it is what most platforms actually do: upstream
components as charts, first-party workloads as kustomize. Rejected as a *target* rather than as a
present state, because the brief's platform is multi-tenant by premise — the thing that grows here
is the number of near-identical workloads, which is precisely what kustomize expresses worst and a
chart with a values list expresses best.

**Convert now.** Rejected on sequencing, not on merit. There is one workload, so a chart would be a
generalisation with a single instance to generalise from — and the three behaviours above would be
reimplemented against no second case to check them with. The honest trigger is the second tier.

**Helm `--post-renderer` with kustomize.** Both mechanisms, two tools in the sync path, and ArgoCD's
support for it needs a custom plugin or config management plugin. More moving parts than either
option it combines.

## Consequences

- The platform has two deployment idioms, and that is recorded as interim rather than presented as
  design. Anyone reviewing it can see which parts are the shape we want and which are the shape the
  promotion mechanism produced.
- **Nothing in CI enforces the convergence.** `check-manifests.py` checks the rendered output of both
  idioms equally, so neither is privileged by a gate, and this record is the only thing that says the
  split is temporary.
- The trigger is a second workload or a second merchant tier, whichever arrives first. Adding one on
  the current structure means copying a directory tree, so the cost of not converging becomes
  visible exactly when the decision is due.
- The three replication requirements above are the acceptance criteria for the migration, and the
  first of them needs a test that proves a digest change restarts the pods — which this repository
  does not currently have for the kustomize path either.
