# `modules/cluster`

EKS: an Auto Mode cluster for scale-out, a small tainted managed node group for
the admission path, API-only authentication, and envelope encryption of
Kubernetes secrets with a customer-managed key.

## Who can reach the Kubernetes API

The module defaults to **no public endpoint**: `endpoint_public_access = false`,
`public_access_cidrs = []`. Both halves matter, because an empty CIDR list on
its own fails open — `publicAccessCidrs` is optional at the EKS API and an
absent value means `0.0.0.0/0`. The two variables therefore validate each other.

### Why not simply allowlist CI

Because there is nothing honest to allowlist. The only principal that needs the
Kubernetes API is `terraform apply`, and only for the two Helm releases in
`modules/gitops` — delivery itself is ArgoCD pulling from Git, from inside the
cluster. Terraform runs exclusively on GitHub-hosted runners
([0008](../../../docs/decisions/0008-terraform-runs-only-in-ci.md),
[0009](../../../docs/decisions/0009-github-hosted-runners.md)), which have no
stable egress range. GitHub publishes the Actions ranges at
`https://api.github.com/meta`, and pinning them would reduce "the internet" to
"anyone who can run a workflow on GitHub-hosted infrastructure" — a set that
includes every GitHub account, that changes without notice, and that is wide
enough to need its own change process. That is not a boundary; it is a larger
number in a field that looks like a boundary.

So the choice is not "open vs. narrow". It is "public endpoint vs. a private
endpoint plus a deliberate access path".

### The access paths, and what each costs

Private endpoint, in preference order:

1. **An ephemeral in-VPC executor for the Helm stage.** CI assumes its role
   through OIDC and starts a build in the VPC (CodeBuild, or an ECS task) that
   runs only the `modules/gitops` apply. No standing host, nothing inbound, and
   the runner still holds no long-lived credential. It costs a second execution
   surface and a split apply, which is the same split
   [0008](../../../docs/decisions/0008-terraform-runs-only-in-ci.md) already
   names as the strongest argument for separating cluster and add-on state.
2. **An SSM tunnel.** `aws ssm start-session` port-forwarding through an
   SSM-managed instance in a private subnet. Works from a GitHub-hosted runner
   with no inbound rules anywhere, but it is a standing instance to patch and a
   standing target, which is most of what Auto Mode was chosen to avoid.
3. **Self-hosted runners in the VPC.** Rejected in
   [0009](../../../docs/decisions/0009-github-hosted-runners.md): CI is the part
   of a platform most likely to be compromised, so it is the last thing to put
   inside the network.

Public endpoint, if it is turned on anyway: the CIDR list must be non-empty and
no entry wider than a `/16`, and the honest description of what it buys is
"fewer scanners", not "an access boundary".

### Residual risk, stated plainly

With the default posture, a from-scratch `terraform apply` from a
GitHub-hosted runner **cannot reach the API** and the two Helm releases fail.
That is deliberate: the module fails closed and the platform has to choose an
access path, rather than inheriting `0.0.0.0/0` because the bootstrap was easier
that way. Until one of the paths above is built, enabling the public endpoint
with a CIDR list is the documented interim — and while it is on, the exposure is
that cluster-admin for the one administrator this cluster has (the pipeline's
role, see `admin_principal_arns`) is reachable from the allowlisted ranges, with
IAM as the only thing in the way. Private access from inside the VPC is on in
every case, so in-cluster clients are unaffected either way.

`audit` and `authenticator` control-plane logs are on (`log_types`), which is
what makes "who reached it, and what did the authenticator decide" answerable
after the fact rather than during the incident.
