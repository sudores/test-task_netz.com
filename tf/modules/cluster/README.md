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

## Node hardening: what covers which nodes

This is the part worth reading before trusting the word "hardened" anywhere
near this module.

| Control | Managed node group | Auto Mode node pools |
| --- | --- | --- |
| IMDSv2 required, `http_put_response_hop_limit = 1` | set here | **not settable** — AWS owns the launch template |
| Encrypted gp3 on the OS and data volumes | set here, both devices | covered only by the regional EBS encryption default |
| Bottlerocket (no shell, read-only root) | set here | AWS chooses the AMI |
| Node auto-repair | set here | operated by Auto Mode |
| `instance_metadata_tags = disabled` | set here | **not settable** |
| Additional IAM policies on the node role | per group, here | AWS owns the node role |

Auto Mode is the primary compute
([0002](../../../docs/decisions/0002-auto-mode-over-karpenter.md)). The managed
node group exists only so the admission path does not depend on capacity that
appears after admission succeeds, and it is kept small. So the column with the
most entries is the column with the fewest nodes, and the review finding that
said so was right.

### What is actually configurable for Auto Mode

Nothing from Terraform beyond which built-in pools are enabled. The settings
that exist live on Kubernetes objects:

- **`NodeClass` (`eks.amazonaws.com/v1`)** — the node role, subnet and security
  group selectors, SNAT and network-policy behaviour, and ephemeral storage
  size/IOPS/throughput. A *custom* NodeClass and NodePool are the supported way
  to change any of it, and they are Kubernetes resources, so they belong to
  ArgoCD under this repository's Terraform/GitOps split
  ([0007](../../../docs/decisions/0007-two-helm-releases-then-gitops.md)) — not
  to a `kubernetes_manifest` resource here, which would put cluster state back
  into Terraform state.
- **Nothing at all** for the instance metadata options, the AMI, user data or
  the instance profile. Those are properties of a launch template AWS creates,
  and neither the EKS API nor the upstream Terraform module exposes them.

### What that leaves exposed

Unverified, and therefore written as a question rather than a reassurance: **the
IMDS hop limit on Auto Mode nodes has not been read off a running cluster from
this environment** (nothing here is executed, see the README register). If AWS
launches Auto Mode nodes with a hop limit greater than 1, a compromised
container on Auto Mode capacity can reach `169.254.169.254` and obtain the node
role's credentials — the exact escape the managed node group's `metadata_options`
closes. The node role Auto Mode uses is AWS-managed and scoped to joining the
cluster and pulling images, which bounds the damage; it does not remove it.

Two things to do about it, in order:

1. Read it, once there is a cluster:

   ```bash
   aws ec2 describe-instances \
     --filters Name=tag:eks.amazonaws.com/compute-type,Values=auto \
     --query 'Reservations[].Instances[].MetadataOptions'
   ```

   If `HttpPutResponseHopLimit` is not 1, the gap is real and the mitigation is
   the next item, not a launch template.
2. Block pod egress to the link-local metadata address in the CNI layer — a
   `NetworkPolicy` (or the NodeClass's network-policy settings) denying
   `169.254.169.254/32` from workload namespaces. That is a GitOps change, and
   it is the only mitigation that works regardless of what the launch template
   says, because it does not depend on owning the launch template.

### The regional encryption default, and what it is not

`enable_regional_ebs_encryption_default` asserts
`aws_ebs_encryption_by_default`, which applies to every `CreateVolume` in the
account and region — including the ones Auto Mode's launch templates make. Two
things it is not:

- It is **not retroactive**. Volumes that already exist stay as they are, which
  is why the cluster depends on it rather than merely coexisting with it.
- It is **not a customer-managed key**. The default key is AWS-managed, so the
  grant that decrypts a node volume is not one this platform can revoke the way
  it can revoke the cluster's secret-encryption key. Making it a CMK means
  `aws_ebs_default_kms_key` plus a key policy that Auto Mode's node role can
  use; get that policy wrong and nodes fail to launch with an EBS error, which
  is why it is not shipped as a default.
