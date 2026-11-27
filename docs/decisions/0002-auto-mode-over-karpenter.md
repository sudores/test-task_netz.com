# 0002 — EKS Auto Mode instead of a self-installed Karpenter

**Status:** accepted · **Date:** 2026-11-27

## Context

The brief asks for "EKS cluster with a managed node group and Karpenter for scale-out" and an "AWS
Load Balancer Controller ingress". Taken literally that means we own: the Karpenter controller and
its chart, a controller IRSA role, a node IAM role and instance profile, an SQS interruption queue
with EventBridge rules feeding it, subnet and security-group discovery tags, plus the LB controller
with its own IRSA role and a roughly 350-statement IAM policy.

EKS Auto Mode is AWS-operated Karpenter: the same `karpenter.sh/v1` NodePool API, with the
controller, node AMIs, node IAM role, instance profile and interruption plumbing operated by AWS.
Enabling it also turns on cluster-managed load balancing and block storage.

## Decision

Auto Mode with its built-in `system` and `general-purpose` node pools, **plus a small tainted
managed node group**, and no self-installed Karpenter, LB controller or EBS CSI driver anywhere in
the repository. Ingress is served by Auto Mode's `eks-auto-alb` IngressClass.

The managed node group exists for one reason: ArgoCD and the admission path (Gatekeeper, Ratify)
must not depend on capacity that only appears once admission succeeds. It is tainted so nothing else
lands there.

The brief's Karpenter and LB-controller line items are therefore met by their AWS-operated
equivalents, which is stated plainly in the README rather than left for a reviewer to notice.

## Consequences

Good:

- Around 200 lines of IAM, a queue, and two controllers we no longer own, patch, or get paged about.
- No node IAM role or instance profile of ours for a compromised pod to aim at.
- No Helm release outside ArgoCD, which keeps the Terraform/GitOps boundary clean (see
  [0007](0007-two-helm-releases-then-gitops.md)).

Costs, accepted knowingly:

- **The mixture costs three add-ons back.** On an Auto-Mode-only cluster, `vpc-cni`, `kube-proxy`
  and CoreDNS are redundant because AWS operates them. AWS documentation is explicit that as soon as
  non-Auto compute joins, those add-ons are required again for the managed nodes. So the node group
  buys scheduling independence for admission and costs three add-ons — which is why it stays small.
- **Auto Mode carries a per-instance management fee** on top of EC2.
  [`COST_NOTES.md`](../../COST_NOTES.md) names it as a real line item and reasons about its shape —
  proportional to Auto capacity, additive to the instance rate, and avoided on the managed node
  pool. It deliberately does not quote a rate, here or there: there is no account and no usage data
  in this environment, so a figure would be invented rather than measured. Reading it off the
  pricing page and multiplying it by the managed pool's floor is the one calculation worth doing
  first.
- **Less tuning freedom.** Only the two built-in node pools are enabled, and node AMIs and their
  replacement cadence are AWS's. Workloads must tolerate node replacement, which they should anyway.
- CoreDNS has to be pinned away from Auto capacity, or a consolidation decision can evict cluster
  DNS. Done with a nodeAffinity on AWS's own `eks.amazonaws.com/compute-type` label rather than one
  of our pool labels, so it survives our labels changing.

## Unwind path

Deliberately cheap, and kept cheap:

1. `compute_config.enabled = false` in `modules/cluster`.
2. Add Karpenter as an ArgoCD Application (wave 0) and the controller IRSA role, node role, instance
   profile, SQS queue and EventBridge rules to `modules/cluster`.
3. Nothing in the network changes: `modules/network` already tags private subnets with
   `karpenter.sh/discovery`, which is otherwise unnecessary under Auto Mode and is kept exactly so
   this step is not a network change.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Self-installed Karpenter | most control, and the most surface we own and must patch; the brief's wording is satisfied either way |
| Cluster Autoscaler + ASGs | per-AZ ASG sprawl, no bin-packing, slower to react, and it cannot pick instance types for a pod |
| Fargate only | no DaemonSets, so no admission agents, no node-level scanning, no OTel node collector |
