# The platform chart

Terraform installs this chart once, and from the first reconcile onwards ArgoCD
manages it from Git. `values.yaml` is the inventory: the projects, the add-ons
with their versions, and the workload generator, in one file you can read top to
bottom.

This document carries the two things that do not fit in a comment: the
derivation of the add-on project's cluster-scoped resource list, which somebody
will ask you to defend, and the break-glass procedure for when reconciliation
has to stop *now*.

## Three projects, and what each one may do

| Project | Holds | Destinations | Cluster-scoped | Namespaced |
| --- | --- | --- | --- | --- |
| `platform-root` | the self-managing root Application | `argocd`, `checkout` | none | AppProject, Application, ApplicationSet, ServiceAccount |
| `platform` | the add-on Applications | the six add-on namespaces plus `checkout` | enumerated, see below | everything except Argo CD's own kinds and External Secrets' |
| `platform-tenants` | the ApplicationSet's merchant workloads | `checkout` | none | nine kinds, enumerated |

One project cannot express this, because every Application in a project gets
that project's privileges — so a single project grants the workloads what the
add-ons need, and what the add-ons need is the ability to write a
`ClusterRoleBinding`. The path that matters is specific: the pipeline commits to
`gitops/apps/checkout/overlays/**` without review (`.github/rulesets/README.md`
explains why that bypass cannot be scoped to a path in GitHub), so that is the
least-reviewed input to the cluster. It is now in `platform-tenants`, which can
create nine namespaced kinds in one namespace and nothing cluster-scoped at all.

Two mechanics are worth stating because the single project this replaced got
both wrong:

* **ArgoCD picks the list by the resource's scope, not by what the manifest
  asks for.** A `ClusterRole` is cluster-scoped even with a `metadata.namespace`
  set on it, so it is checked against `clusterResourceWhitelist` /
  `clusterResourceBlacklist`. Listing it under `namespaceResourceBlacklist` —
  which is what this chart used to do — is a no-op, and alongside
  `clusterResourceWhitelist: */*` it read as a control while permitting
  everything.
* **`destinations` is checked per resource, not only per Application.** The
  namespace of each object in the Application has to be permitted too, which is
  what refuses a manifest that names `kube-system`. Cluster-scoped objects have
  no namespace and are not covered by it — the cluster lists are the only thing
  in front of them.

### The limit of all of this

These lists govern what **ArgoCD applies**. They say nothing about what an
add-on's controller does afterwards with the `ClusterRole` it legitimately
installed: Gatekeeper, External Secrets and the VictoriaMetrics operator all run
with broad cluster permissions by design, and compromising one of those pods is
not something an AppProject can prevent. What the split buys is that a *merged
manifest* — the thing a pull request or the pipeline can produce — can no longer
reach those privileges directly. That is a narrower claim than "the cluster is
segmented", and it is the true one.

Gatekeeper's own controller also generates `ValidatingAdmissionPolicy` objects
from ConstraintTemplates at runtime, using its own RBAC. No project list governs
those either.

## Deriving the add-on project's `clusterResourceWhitelist`

The list is not a guess at what a Kubernetes platform usually needs. Each entry
traces to something in `values.yaml`, and this is the trace:

| Entry | Needed by | Why |
| --- | --- | --- |
| `""/Namespace` | `namespaces` | `gitops/platform/namespaces` creates seven namespaces with their Pod Security labels. Creating a namespace does not imply writing into it: `destinations` is enumerated separately. |
| `apiextensions.k8s.io/CustomResourceDefinition` | gatekeeper, ratify, external-secrets, argo-rollouts, trivy-operator, observability | every add-on here is an operator. `installCRDs: true` is set explicitly for External Secrets and Argo Rollouts. |
| `rbac.authorization.k8s.io/ClusterRole` | all six charts | a controller with no ClusterRole cannot watch the resources it exists for. |
| `rbac.authorization.k8s.io/ClusterRoleBinding` | all six charts | same. |
| `admissionregistration.k8s.io/ValidatingWebhookConfiguration` | gatekeeper, external-secrets | Gatekeeper's admission webhook is the entire point of Gatekeeper; `validatingWebhookFailurePolicy: Fail` in `values.yaml` configures this object. |
| `admissionregistration.k8s.io/MutatingWebhookConfiguration` | gatekeeper | installed by the chart even with mutation unused. |
| `templates.gatekeeper.sh/ConstraintTemplate` | `gatekeeper-policies` | `policy/templates/` — five of them. |
| `constraints.gatekeeper.sh/*` | `gatekeeper-policies` | `policy/constraints/` — the kinds are *generated* by their ConstraintTemplates, so they cannot be enumerated here at all. A wildcard kind inside one group is narrow: that group contains nothing but constraints. |
| `externaldata.gatekeeper.sh/Provider` | ratify | Ratify registers itself as Gatekeeper's external data provider; `ratify-provider` is the name `policy/templates/ratify-verified-images.yaml` calls. |
| `config.ratify.deislabs.io/*` | `ratify-config`, ratify | `gitops/platform/ratify` writes a `Store` and a `Verifier`. Ratify's cluster-wide CRs live in this group and its `Namespaced*` variants are namespaced, falling under the namespace lists instead. The group is granted rather than each kind, because which trust objects the chart itself ships depends on its values. |

Two corroborations that this is the real set rather than a plausible one:

* `helm template platform charts/platform` renders the add-on list, and
  `ignoreDifferences` in `templates/platform-applications.yaml` already names
  `CustomResourceDefinition`, `ValidatingWebhookConfiguration` and
  `MutatingWebhookConfiguration` for their rotated CA bundles — written before
  this list existed, for an unrelated reason.
* Everything *not* on the list was checked against the same six charts:
  `APIService`, `StorageClass`, `IngressClass`, `PriorityClass`, `RuntimeClass`,
  `ValidatingAdmissionPolicy`, `FlowSchema` and
  `mutations.gatekeeper.sh/Assign`-likes. None of them is installed by anything
  in `values.yaml`. `PodSecurityPolicy` does not exist in a supported Kubernetes
  version and is not listed for that reason rather than as a judgement.

**The failure mode if this list is too narrow** is the acceptable one: an add-on
upgrade that starts shipping a new cluster-scoped kind fails to sync with
`resource ... is not permitted in project`, naming the kind. The failure mode of
`*/*` was a `ClusterRoleBinding` to `cluster-admin` arriving in one merged
manifest.

### Why there is no `clusterResourceBlacklist` on the add-on project

Against an enumerated whitelist a blacklist forbids what is already forbidden,
and a redundant list reads as a control it is not. The kinds one would most want
to blacklist — `ClusterRole` and `ClusterRoleBinding` — are exactly the ones the
add-ons install, so they cannot be blacklisted without breaking the platform.
For those the control is not a project list at all: it is
`policy/constraints/cluster-admin-bindings.yaml`, a Gatekeeper constraint that
refuses a binding to `cluster-admin` whatever creates it.

`platform-tenants` does carry a blacklist, and there it is not redundant in the
way that matters: it denies regardless of the whitelist, so it survives somebody
adding a line to the whitelist later.

### Why `Secret` is not blacklisted on the add-on project

It used to be, on the single project, and that would have broken the first
install. The add-on charts ship `Secret` objects — Grafana's generated admin
password in the VictoriaMetrics stack, Gatekeeper's empty webhook-certificate
placeholder, trivy-operator's config. A `Secret` committed to this repository
would be aimed at the workload, and the workload's project refuses it by
omission from `namespaceResourceWhitelist`, which is stronger than a blacklist
because it cannot be defeated by adding a kind.

## What this needs in Terraform

`tf/modules/gitops` writes the server-level `policy.csv`, scoped to `platform/*`
— the project name, not a prefix. The add-on project deliberately keeps the name
`platform` so those rows keep working, but the two new projects have no
server-level rows, which means **a platform admin cannot act on the root or the
tenant applications until `policy.csv` is extended.** That is not cosmetic: it
is what suspending a single application through ArgoCD depends on.

The rows to add to `local.rbac_policy_csv` in `tf/modules/gitops/main.tf`:

```
p, role:platform-admin, applications, *, platform-root/*, allow
p, role:platform-admin, applications, *, platform-tenants/*, allow

p, role:release-manager, applications, get, platform-tenants/*, allow
p, role:release-manager, applications, sync, platform-tenants/*, allow
p, role:release-manager, applications, action/*, platform-tenants/*, allow
p, role:release-manager, logs, get, platform-tenants/*, allow
p, role:release-manager, applications, get, platform-root/*, allow

p, role:developer, applications, get, platform-tenants/*, allow
p, role:developer, logs, get, platform-tenants/*, allow
p, role:developer, applications, get, platform-root/*, allow
```

Written out rather than collapsed to `platform*/*`. ArgoCD's glob matcher treats
`/` as a separator, so `platform*/*` would in fact match all three — but a
pattern that silently picks up a fourth project nobody reviewed is the kind of
convenience that becomes the next finding.

## Pinned versions

Add-on chart versions are exact, resolved in `docs/supply-chain-pins.md`. A range
would mean the cluster's contents can change without a commit.
