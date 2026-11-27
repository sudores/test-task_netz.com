# Admission policy

Gatekeeper constraint templates and the constraints that switch them on. ArgoCD
syncs this directory as the `gatekeeper-policies` application at sync wave 0 —
after Gatekeeper itself is Healthy, and before any workload exists.

## Why there are two directories

A `Constraint` is a custom resource whose CRD is created by its
`ConstraintTemplate`. Apply both at once and the constraints fail: their kind
does not exist yet. So the templates carry `sync-wave: "0"` and the constraints
`sync-wave: "1"` *within* this application, and the constraints also carry
`SkipDryRunOnMissingResource=true` so ArgoCD's dry run does not fail on the
first sync for the same reason.

Resource-level waves order resources inside one application's sync, independently
of the application's own wave. That is what makes a two-stage CRD rollout work
without splitting it into two applications.

## Why everything is scoped to the `checkout` namespace

The image constraints — digest-only, allowed registries, signature verified —
apply to `checkout` and nowhere else. That is a deliberate limitation, and the
reason is worth stating plainly rather than leaving as an apparent oversight:

**upstream Helm charts reference their images by tag.** Gatekeeper, External
Secrets, Argo Rollouts and the VictoriaMetrics stack all do. A cluster-wide
digest-only constraint would reject every one of them, and the usual response to
that is to delete the constraint.

What stands in for it on the platform side: each add-on is pinned to an exact
chart version (`charts/platform/values.yaml`, resolved in
`docs/supply-chain-pins.md`), and trivy-operator rescans what is actually
running — so a CVE in an add-on image is found even though the reference is a
tag. It is weaker than digest pinning, and it is the trade made.

Our own code gets the strong version: digest-only, from an ECR registry, signed
by the one workflow allowed to sign it.

## What is deliberately *not* here

Pod Security Admission already enforces non-root, no privilege escalation,
dropped capabilities, seccomp and no host namespaces — per namespace, by label,
in `gitops/platform/namespaces`. Those checks are in the API server rather than
in a webhook, so they cannot fail open when Gatekeeper is unavailable.

Reimplementing them as constraints would mean two sources of truth for the same
rule, and the webhook copy is the weaker one. Gatekeeper is used here for the
things PSA cannot express: provenance, signatures, resource hygiene and
ownership labels.
