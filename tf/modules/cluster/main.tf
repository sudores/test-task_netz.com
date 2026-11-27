# ---------------------------------------------------------------------------
# EKS cluster: Auto Mode for scale-out, plus managed node groups for what must
# not sit on Auto capacity.
#
# WHY AUTO MODE RATHER THAN A KARPENTER INSTALL
# Auto Mode is AWS-operated Karpenter. It is the same karpenter.sh/v1 NodePool
# API, with the controller, the node AMIs, the node IAM role, the instance
# profile and the SQS interruption plumbing operated by AWS. The brief asks for
# "Karpenter for scale-out"; this is Karpenter, with roughly 200 lines of IAM
# and an interruption queue that we no longer own, patch or get paged about.
# Reasoning and unwind path: docs/decisions/0002-auto-mode-over-karpenter.md.
#
# WHY MANAGED NODE GROUPS AS WELL
# The admission path (Gatekeeper, Ratify) and ArgoCD must not depend on capacity
# that only exists once admission succeeds. Those nodes are tainted so nothing
# else lands on them.
#
# WHAT THAT MIXTURE COSTS, STATED PLAINLY
# On an Auto-Mode-only cluster, vpc-cni, kube-proxy and CoreDNS are redundant --
# AWS operates them. The moment non-Auto compute joins, AWS docs are explicit
# that those three add-ons are required again, because the managed nodes need
# them. So the node group buys scheduling independence for admission and costs
# three add-ons back. That is the trade, and it is why the group stays small.
# ---------------------------------------------------------------------------

locals {
  # EKS writes taint effects as NO_SCHEDULE; Kubernetes writes the same thing as
  # NoSchedule. Translated once, here, so a toleration this module generates
  # cannot fail to match a taint it also generates.
  taint_effects = {
    NO_SCHEDULE        = "NoSchedule"
    NO_EXECUTE         = "NoExecute"
    PREFER_NO_SCHEDULE = "PreferNoSchedule"
  }

  # CoreDNS has to tolerate every taint on every managed node group, because it
  # must be schedulable on managed capacity -- see the add-on config below.
  node_group_tolerations = [
    for taint in flatten([for group in var.node_groups : values(group.taints)]) : {
      key      = taint.key
      value    = taint.value
      operator = "Equal"
      effect   = local.taint_effects[taint.effect]
    }
  ]

  tags = merge(var.tags, { Component = "cluster" })
}

# ---------------------------------------------------------------------------
# Regional EBS encryption default
#
# The only hardening control in this module that reaches EKS Auto Mode nodes.
# Auto Mode's launch templates are AWS's, so there is no volume declaration to
# add `encrypted = true` to the way the managed node group below does it. What
# can still be asserted is the default every CreateVolume call in the region
# inherits, whoever makes it -- which covers Auto Mode node volumes, and
# anything else that forgets.
#
# This is a per-account, per-region setting rather than a per-cluster one. It is
# declared here anyway, for the same reason enhanced scanning is declared in
# modules/registry: each environment is its own account
# (docs/decisions/0004-state-in-each-account.md), so there is exactly one caller
# per region and no second owner to fight over the value.
#
# Two honest limits. It does not re-encrypt volumes that already exist, so it
# has to be true before the first node launches -- hence the depends_on below,
# because Terraform would otherwise be free to create the cluster first. And it
# selects the AWS-managed key for EBS, not a key whose policy we write: a
# customer-managed default is a one-line addition (aws_ebs_default_kms_key) and
# a key policy that Auto Mode's node role can use, which is a change to make
# deliberately rather than as a side effect of this block. README.md says what
# that would buy.
# ---------------------------------------------------------------------------

resource "aws_ebs_encryption_by_default" "this" {
  count = var.enable_regional_ebs_encryption_default ? 1 : 0

  enabled = true
}

module "eks" {
  # Pinned to the commit behind v21.30.2.
  source = "git::https://github.com/terraform-aws-modules/terraform-aws-eks.git?ref=25c846a384bc66d16cc801d2f851431deb38de5d" # v21.30.2

  name               = var.name
  kubernetes_version = var.kubernetes_version

  # Carried by the cluster role, the Auto Mode node role and every managed node
  # group's role. Three separate arguments because upstream creates three
  # separate roles; the pipeline's boundary conditions iam:CreateRole on this
  # policy, so a role upstream creates without it fails the apply. Names
  # verified against this module's variables.tf at the pinned ref, not assumed.
  iam_role_permissions_boundary      = var.permissions_boundary_arn
  node_iam_role_permissions_boundary = var.permissions_boundary_arn

  vpc_id                   = var.vpc_id
  subnet_ids               = var.subnet_ids
  control_plane_subnet_ids = var.control_plane_subnet_ids

  endpoint_private_access = true
  endpoint_public_access  = var.endpoint_public_access

  # Passed through unconditionally, including when it is empty. Worth knowing
  # why that is safe rather than assuming it: publicAccessCidrs is optional at
  # the EKS API and an absent value means 0.0.0.0/0, so an empty list is not
  # "deny all" -- it is "whatever EKS decides", which is everything. What makes
  # it safe here is that the variable pair cannot be in that state: the
  # validations refuse an enabled public endpoint with an empty list, so an
  # empty list only ever reaches this line with the endpoint turned off, where
  # it has no effect at all.
  endpoint_public_access_cidrs = var.public_access_cidrs

  enabled_log_types                      = var.log_types
  cloudwatch_log_group_retention_in_days = var.log_retention_days

  # API-only authentication: access entries, no aws-auth ConfigMap. The
  # ConfigMap has no audit trail, no IAM policy semantics and exactly one
  # failure mode -- a bad edit locks everyone out of a live cluster.
  authentication_mode = "API"

  # Deliberately off. With it on, whichever principal happened to run apply
  # becomes a cluster administrator implicitly and invisibly. Admins are listed
  # explicitly below, so "who can administer this cluster" is a line of code
  # rather than a question about CI history.
  enable_cluster_creator_admin_permissions = false

  access_entries = {
    for idx, arn in var.admin_principal_arns : "admin-${idx}" => {
      principal_arn = arn

      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

  # Envelope-encrypt Kubernetes secrets with a customer-managed key, so a secret
  # read out of etcd is useless without a KMS call that is logged and revocable.
  create_kms_key                  = true
  enable_kms_key_rotation         = true
  kms_key_deletion_window_in_days = 30

  encryption_config = {
    resources = ["secrets"]
  }

  # Auto Mode. Setting this also enables the load-balancing and block-storage
  # capabilities in the cluster configuration, which is why there is no
  # aws-load-balancer-controller Helm release and no EBS CSI add-on anywhere in
  # this repository: ingress is served by Auto Mode's eks-auto-alb IngressClass
  # and volumes by its built-in driver.
  #
  # WHAT THIS MODULE CANNOT HARDEN, SINCE AUTO MODE IS THE PRIMARY COMPUTE
  # Auto Mode nodes launch from launch templates AWS owns and does not expose.
  # There is no block_device_mappings, no metadata_options and no AMI choice for
  # them, here or in the upstream module -- so everything the
  # eks_managed_node_groups block below sets (IMDSv2, a one-hop metadata limit,
  # encrypted gp3 on both Bottlerocket volumes) applies to the small tainted
  # platform pool and to nothing else. Per
  # docs/decisions/0002-auto-mode-over-karpenter.md that pool is the minority of
  # the compute, so that block is the minority of the fleet's hardening, and
  # saying otherwise would be the kind of coverage claim an audit exists to
  # catch.
  #
  # Exactly two controls reach Auto Mode capacity from outside those launch
  # templates:
  #   - the regional EBS encryption default below, which applies to volumes
  #     created by launch templates nobody here owns;
  #   - a NodeClass/NodePool, which is a Kubernetes object and therefore
  #     ArgoCD's to own, not Terraform's.
  # README.md lists what is left unverified, how to read it off a live cluster,
  # and what it leaves exposed if the reading comes back wrong.
  compute_config = {
    enabled    = true
    node_pools = var.auto_mode_node_pools
  }

  # Required for the non-Auto nodes. See the header: a mixed cluster needs these
  # three back. most_recent rather than an exact pin because add-on versions are
  # gated per Kubernetes version by AWS, so pinning them needs an
  # `aws eks describe-addon-versions` lookup -- recorded as a conscious
  # exception in docs/supply-chain-pins.md.
  addons = {
    vpc-cni = {
      most_recent = true

      # The CNI must be in place before any node tries to join, or the first
      # nodes come up without pod networking.
      before_compute = true
    }

    kube-proxy = {
      most_recent = true
    }

    coredns = {
      most_recent = true

      # Keep cluster DNS on managed capacity: if CoreDNS can be evicted by an
      # Auto Mode consolidation decision, every workload notices. Expressed as
      # "not on Auto nodes" using AWS's own label rather than one of ours, so
      # it keeps working if our pool labels change.
      configuration_values = jsonencode({
        tolerations = local.node_group_tolerations

        affinity = {
          nodeAffinity = {
            requiredDuringSchedulingIgnoredDuringExecution = {
              nodeSelectorTerms = [{
                matchExpressions = [{
                  key      = "eks.amazonaws.com/compute-type"
                  operator = "NotIn"
                  values   = ["auto"]
                }]
              }]
            }
          }
        }
      })
    }
  }

  eks_managed_node_groups = {
    for name, group in var.node_groups : name => {
      instance_types = group.instance_types
      capacity_type  = group.capacity_type
      ami_type       = group.ami_type

      min_size     = group.min_size
      max_size     = group.max_size
      desired_size = group.desired_size

      labels = group.labels
      taints = group.taints

      iam_role_permissions_boundary = var.permissions_boundary_arn

      # Bottlerocket splits its storage: /dev/xvda holds the read-only OS image
      # and is small by design, /dev/xvdb holds container images and writable
      # state. Both are declared so both are encrypted -- a default OS volume
      # would otherwise be the one unencrypted disk in the account.
      block_device_mappings = {
        os = {
          device_name = "/dev/xvda"

          ebs = {
            volume_size           = 4
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }

        data = {
          device_name = "/dev/xvdb"

          ebs = {
            volume_size           = group.disk_size
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      # IMDSv2 only, one hop: a compromised container cannot curl the instance
      # role's credentials out of the metadata service. This covers the managed
      # node group and only the managed node group -- see compute_config above
      # for what that does and does not say about Auto Mode nodes.
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
        instance_metadata_tags      = "disabled"
      }

      # Lets AWS replace a node that fails its health checks without waiting for
      # a human to notice. On Bottlerocket there is no shell to go and poke it
      # with anyway, which is the point of Bottlerocket.
      node_repair_config = {
        enabled = true
      }

      iam_role_additional_policies = group.iam_role_additional_policies

      update_config = {
        max_unavailable_percentage = group.max_unavailable_percentage
      }

      tags = local.tags
    }
  }

  deletion_protection = var.deletion_protection

  tags = local.tags

  # The regional encryption default has to be in place before the first node
  # volume is created, and nothing else in this module gives Terraform a reason
  # to order the two. Without this, a first apply can create the cluster, launch
  # Auto Mode nodes and set the default afterwards -- leaving exactly the
  # unencrypted volumes the setting exists to prevent, on the nodes that run
  # everything.
  depends_on = [aws_ebs_encryption_by_default.this]
}
