# 0007 — Exactly two Helm releases, then GitOps owns the cluster

**Status:** accepted · **Date:** 2026-11-27

## Context

Terraform can install Helm charts, and it is tempting to install everything that way: one tool, one
apply, one state. The cluster then has two owners with different reconciliation models.

## Decision

Two `helm_release` resources in the entire repository:

1. **argo-cd** — something has to install the thing that installs everything else.
2. **the platform chart** (`charts/platform`) — installed once.

Everything else in the cluster is an ArgoCD Application, declared in that chart's single
`values.yaml`.

The platform release carries `lifecycle { ignore_changes = all }`. The chart contains an Application
pointing at itself in Git, so from the first reconcile onwards ArgoCD owns it. Without
`ignore_changes`, each apply would reassert the installed values while ArgoCD reasserted the
committed ones, and the platform's configuration would depend on which ran most recently.

## Consequences

Good:

- Cluster drift is an ArgoCD concern, not a `terraform plan` diff. An add-on upgrade is a pull
  request, not an apply that needs AWS credentials.
- A failed Helm release cannot leave Terraform state and the cluster disagreeing about twelve
  add-ons, only about one.
- Account-specific values (both IRSA role ARNs, the registry URL) are passed at install as a single
  `global_values` map and re-passed by the root Application as Helm parameters, so no ARN containing
  an account id is ever committed to a public repository.

Costs, accepted knowingly:

- **Changing `charts/platform` is a pull request, never an apply.** That is the intent, and it does
  mean Terraform cannot fix a broken chart; recovery is a Git revert.
- **A from-scratch apply is two-phase.** The Helm provider's host and CA come from the cluster
  module's outputs, which are unknown before the cluster exists. Documented in the README under
  Bootstrapping, and the strongest argument for splitting cluster from add-ons into separate states
  if this grows.
- ArgoCD's own upgrade is a Terraform change, so the one component that cannot self-manage is the
  one managing everything else. Pinned exactly (`argocd_chart_version`) for that reason.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Every add-on as a `helm_release` | puts cluster state in Terraform state; upgrades need AWS credentials; drift shows up as plan noise; and a cluster-wide apply becomes an all-or-nothing operation |
| ArgoCD via the `kubernetes` provider and raw manifests | same two-owner problem, plus hand-maintaining what the chart already does |
| Bootstrap ArgoCD by hand, once | not reproducible, and the first thing someone forgets when rebuilding an environment under pressure |
| ArgoCD managing itself from the start | it cannot install itself; something outside the cluster has to go first |
