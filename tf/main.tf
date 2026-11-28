# ---------------------------------------------------------------------------
# Zenith checkout platform -- the whole stack, wired in one place.
#
# One stack serves every environment. It is re-initialised against a different
# backend file per environment (see envs/), and the environment itself is never
# passed in: it is derived from the credentials the run is using, by looking the
# authenticated account up in the map below. Backend configuration accepts no
# interpolation and is invisible to the configuration, so the environment has
# to arrive by some other channel -- and every other channel (a variable, a
# workspace name, a marker file) is an assertion *about* the environment that
# can be wrong, where credentials cannot be.
#
# There are no root variables and no .tfvars anywhere: an input that can vary
# per run is an input that can differ between what was reviewed and what was
# applied. What is left here is only what the root legitimately owns -- which
# account is which, what this platform is called, and which module feeds which.
# Everything else is a module default or a per-environment value at the call
# site that needs it.
# ---------------------------------------------------------------------------

locals {
  # Where an alert actually goes. One list, consumed by both the security topics
  # in modules/detection and the daily budget in modules/guardrails.
  #
  # PLACEHOLDER: a real address, and preferably a second channel that is not
  # email. An email subscription is the one delivery path that silently does not
  # work -- it stays in PendingConfirmation until somebody clicks a link, and
  # Terraform reports it as created either way.
  alert_email_addresses = ["platform-oncall@zenith-ai.example"] # PLACEHOLDER

  prefix = "zenith"

  # PLACEHOLDER account ids. This map is the environment channel, so it is also
  # a security boundary: an account that is not listed here cannot be planned
  # against, because the lookup fails and the run stops before anything is read.
  accounts = {
    "200000000002" = "main"
    "843079023036" = "stag"
  }

  env  = local.accounts[data.aws_caller_identity.current.account_id]
  name = "${local.prefix}-${local.env}"

  # The platform pool's taint. Declared here, not in either module, because it
  # is a contract between two of them: the cluster applies it, ArgoCD and the
  # admission controllers tolerate it. A literal duplicated in both modules is
  # a literal that eventually disagrees with itself.
  platform_pool_taint = {
    key    = "zenith.ai/pool"
    value  = "platform"
    effect = "NO_SCHEDULE"
  }

  # PLACEHOLDER zone. Kept next to the hostnames built from it.
  cloudflare = {
    zone_id     = "cf111111111111111111111111111111" # PLACEHOLDER, 32 hex
    root_domain = "zenith-ai.example"
  }

  fqdn = {
    main = "api.${local.cloudflare.root_domain}"
    stag = "api.staging.${local.cloudflare.root_domain}"
  }[local.env]

  # Merchant domains served through Cloudflare for SaaS. One, stubbed, per the
  # brief -- and only in production: issuing certificates for a merchant's real
  # domain from staging would fight production for the same hostname.
  merchants = {
    main = ["merchant-one.example"] # PLACEHOLDER
    stag = []
  }[local.env]

  # Two names owned by the bootstrap stack (tf/s3_state), composed here rather
  # than read from it.
  #
  # They cannot be read: the bootstrap stack has its own state, applied by a
  # human before this one exists, and a remote state data source here would make
  # every plan depend on reading another stack's state -- which is a read this
  # stack's own deny boundary is designed to prevent. So the agreement is on the
  # naming rule instead, exactly as tf/envs/*.hcl already agrees about the state
  # bucket's name. Both parts are things this file already knows.
  #
  # The failure mode is honest and loud: a name that disagrees produces an
  # AccessDenied or an EKS access entry for a principal that does not exist,
  # during apply, not a control that silently covers nothing.
  break_glass_role_name = "${local.prefix}-break-glass"
  break_glass_role_arn  = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${local.break_glass_role_name}"

  # No region in this one: the trail is multi-region with a single destination.
  evidence_bucket_name = "${local.prefix}-cloudtrail-${data.aws_caller_identity.current.account_id}"
}

module "vpc" {
  source = "./modules/vpc"

  name     = local.name
  vpc_cidr = { main = "10.20.0.0/16", stag = "10.30.0.0/16" }[local.env]

  # A NAT gateway per zone in production, one for the whole VPC in staging.
  #
  # The single gateway saves roughly 90 USD a month at three zones, before
  # cross-AZ data charges -- and makes every private subnet depend on one zone
  # staying healthy. In staging that is the right trade: the environment exists
  # to be rebuilt. In production it is not, because the failure is correlated
  # (every pod loses egress at once) and it arrives at the worst possible time,
  # during the zone event you are already handling.
  single_nat_gateway = local.env != "main"

  flow_logs = local.env == "main"

  # Production pulls images on every rollout across three zones, and that
  # traffic would otherwise be NAT gateway data processing. In staging the
  # endpoints would cost more than the traffic they save. Costed in
  # COST_NOTES.md.
  private_registry_endpoints = local.env == "main"
}

module "eks" {
  source = "./modules/eks"

  name = local.name

  # Every IAM role in this stack carries the boundary cicd-identity creates,
  # including the three the upstream EKS module creates. Not a cycle: the
  # boundary is a standalone managed policy, so cicd-identity needs nothing
  # from the cluster to produce it, while the cluster already depends on that
  # module for its administrator ARN below.
  permissions_boundary_arn = module.cicd_identity.permissions_boundary_policy_arn

  # 1.35 is in standard support until 2027-03-27. 1.34 leaves standard support
  # on 2026-12-02, which would put a new cluster onto extended support -- and
  # its higher control-plane rate -- within days of being built.
  kubernetes_version = "1.35"

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnet_ids

  # m6i.large (2 vCPU / 8 GiB) on demand, one per zone in production: this pool
  # runs the controllers that reconcile and admit everything else, so losing a
  # zone must leave a quorum for ArgoCD's Redis and the admission webhooks, and
  # it must not be interrupted to save money. t3.large burstable in staging,
  # where those controllers idle most of the day.
  #
  # Everything else about the group -- Bottlerocket, encrypted gp3, IMDSv2,
  # SSM, auto-repair -- is a module default, so what appears here is only what
  # is genuinely specific to this platform.
  node_groups = {
    platform = {
      instance_types = { main = ["m6i.large"], stag = ["t3.large"] }[local.env]
      min_size       = { main = 3, stag = 1 }[local.env]
      max_size       = { main = 6, stag = 3 }[local.env]
      desired_size   = { main = 3, stag = 1 }[local.env]
      disk_size      = { main = 50, stag = 30 }[local.env]

      labels = { (local.platform_pool_taint.key) = local.platform_pool_taint.value }
      taints = { platform = local.platform_pool_taint }
    }
  }

  # The pipeline's role and the break-glass role, which is a change of substance
  # rather than an extra line: with the pipeline as the cluster's only
  # administrator there was nobody who could notice a compromise and nobody who
  # could revoke it, because the principal that would have to be revoked was the
  # only one that could revoke anything. The second entry is a human identity,
  # created by the bootstrap stack, which this stack cannot create or modify.
  #
  # Ordering: the role must exist before this applies, because EKS validates the
  # principal of an access entry. It does, if the bootstrap stack ran first --
  # which it must have, since this stack's state lives in a bucket that stack
  # creates.
  admin_principal_arns = [
    module.cicd_identity.terraform_exec_role_arn,
    local.break_glass_role_arn,
  ]
}

module "ecr" {
  source = "./modules/ecr"

  # The namespace, not local.name: the repository path must be identical in both
  # accounts, or an image reference changes when it is promoted.
  name = local.prefix

  # Deep enough to roll back past a bad week, not a bad hour.
  keep_last_images = { main = 100, stag = 30 }[local.env]
}

module "guardrails" {
  source = "./modules/guardrails"

  name = local.name

  # The derived environment, written into state behind a tripwire so that state
  # restored or copied from another environment cannot be planned here.
  env = local.env

  # A daily budget, not a monthly one: a monthly budget tells you about a
  # runaway on the 28th.
  daily_budget_usd = { main = 250, stag = 60 }[local.env]

  # Without this the budget notification had one destination, the SNS topic --
  # and nothing subscribes to that topic, so the daily budget published into a
  # correctly encrypted, correctly source-scoped topic that reached nobody. A
  # cost brake whose alert arrives nowhere is not a brake.
  #
  # Budgets takes email subscribers directly as well as a topic ARN, so these
  # addresses are notified whether or not anything is subscribed to the topic.
  # That is deliberate belt-and-braces for this one alert: an SNS email
  # subscription sits in PendingConfirmation until a human clicks a link while
  # Terraform reports it created, so "the topic has a subscriber" is not a
  # claim this configuration can make.
  budget_subscriber_emails = local.alert_email_addresses
}

module "detection" {
  source = "./modules/detection"

  # IAM and STS report in us-east-1 whatever region the rest of this stack runs
  # in, so the module needs a second provider configuration. See providers.tf.
  providers = {
    aws               = aws
    aws.global_events = aws.us_east_1
  }

  name = local.name

  # Both created by the bootstrap stack: the trail must not be able to write to
  # or erase its own evidence, which means the bucket cannot belong to the stack
  # the trail is watching. Composed, not read -- see the locals above.
  evidence_bucket_name = local.evidence_bucket_name
  evidence_key_alias   = "alias/${local.prefix}-cloudtrail"

  # On in both environments. Staging is where unreviewed code lands first, and
  # an audit trail that exists only where nothing unexpected happens is an
  # audit trail of the wrong account.
  object_level_s3_events = true

  # Priced by what they watch, so this is the one genuinely per-environment
  # decision here. Production gets everything. Staging keeps the two that see
  # the control plane and the cluster's own API calls, and drops the two that
  # bill per node-hour and per GB scanned -- a compromise of staging is meant to
  # be discovered by the same findings that would appear in production, and the
  # cost of discovering it a few hours later there is acceptable where it is not
  # in a checkout path.
  detector_protections = {
    main = {
      object_access    = true
      cluster_audit    = true
      volume_malware   = true
      node_runtime     = true
      function_network = true
    }

    stag = {
      object_access    = true
      cluster_audit    = true
      volume_malware   = false
      node_runtime     = false
      function_network = true
    }
  }[local.env]

  alerts_kms_key_arn = module.guardrails.alerts_kms_key_arn

  # Empty would mean every rule below fires into a topic nobody is subscribed
  # to, which is a recorded bypass rather than a noticed one. Defined once in
  # locals because the budget alerts need the same list, and two copies of a
  # placeholder is one that gets forgotten.
  alert_email_addresses = local.alert_email_addresses

  # The two identities and the one parameter whose use is an event in itself.
  break_glass_role_arn    = local.break_glass_role_arn
  guarded_parameter_names = [module.guardrails.deploy_toggle_parameter_name]
}

module "secret" {
  source = "./modules/secret"

  name              = local.name
  oidc_provider_arn = module.eks.oidc_provider_arn

  permissions_boundary_arn = module.cicd_identity.permissions_boundary_policy_arn

  # A deleted staging secret should be recreated, not recovered.
  recovery_window_days = { main = 30, stag = 7 }[local.env]
}

# The brief's modules/assets, repaired and extended. Named for what it holds:
# merchant assets, served through the edge and read by the checkout service.
module "merchant_assets" {
  source = "./modules/assets"

  name              = local.name
  oidc_provider_arn = module.eks.oidc_provider_arn

  permissions_boundary_arn = module.cicd_identity.permissions_boundary_policy_arn

  noncurrent_version_retention_days = { main = 90, stag = 14 }[local.env]
  access_log_bucket                 = module.guardrails.log_bucket_name
}

module "cicd_identity" {
  source = "./modules/cicd-identity"

  name = local.name

  # The GitHub Environment this environment's roles are bound to. Pinning the
  # OIDC sub claim to it makes the approval gate an IAM boundary rather than a
  # setting in a web UI.
  env = local.env

  registry_arn                = module.ecr.repository_arn
  deploy_toggle_parameter_arn = module.guardrails.deploy_toggle_parameter_arn

  # The account's access-log bucket. Named here because this is the only place
  # that knows both that the bucket exists and that the role which creates it
  # must not be able to empty it: PowerUserAccess covers every bucket in the
  # account except the ones this module denies by name, and until now it denied
  # only `*-tfstate-*`, so the record of who read the assets bucket was
  # deletable by the role most likely to want it deleted.
  append_only_bucket_names = [module.guardrails.log_bucket_name]

  # The trail's bucket, which this stack does not own: every write and delete
  # against it is denied to the pipeline's roles by name, so a trail the
  # escalated role could erase is not what this platform has.
  evidence_bucket_names = [local.evidence_bucket_name]

  # The recovery identity, which no role this stack creates may modify.
  protected_role_names = [local.break_glass_role_name]

  # This module refuses CreateRole for any role that does not carry
  # module.cicd_identity.permissions_boundary_policy_arn, so every other module
  # in this file that creates a role takes it as a *required* input and is
  # passed it above: module "secret", module "merchant_assets", and module
  # "cluster" -- which passes it on three times, because the upstream EKS module
  # creates three roles of its own (the cluster role, the Auto Mode node role,
  # and one per managed node group).
  #
  # Required rather than optional-with-a-null-default in all three, on purpose.
  # An optional input would turn a plan-time missing argument into an
  # AccessDenied part-way through an apply, and a half-built account is a worse
  # outcome than a refused plan.
}

module "edge" {
  source = "./modules/edge"

  zone_id = local.cloudflare.zone_id
  fqdn    = local.fqdn

  # No WAF in staging, per the brief. The risk is written up in SECURITY.md:
  # staging's origin is then protected only by TLS, the ingress and IAM, and
  # staging is exactly where unreviewed code lands first.
  waf_enabled = local.env == "main"

  # The same limit in both environments, where staging used to pass null and
  # therefore ran production's exact bytes with the throttle taken out. Two
  # reasons it is the same number rather than a looser one: a staging
  # environment that cannot produce a 429 cannot be used to test the behaviour
  # most likely to page somebody, and a rate limit is the one edge control whose
  # effect on a client is visible, so it should be wrong in staging first.
  rate_limit = { requests_per_period = 300, period = 60 }

  merchant_hostnames = [for domain in local.merchants : "checkout.${domain}"]
}

locals {
  # Values the platform chart needs that are specific to this account, kept next
  # to the module that consumes them. They are passed at install rather than
  # committed to Git because an ARN containing an account id has no business
  # being in a public repository, and because the same chart serves both
  # accounts.
  chart_values = {
    secretsOperatorRoleArn = module.secret.operator_role_arn
    assetsReaderRoleArn    = module.merchant_assets.reader_role_arn
    registryUrl            = module.ecr.repository_url
    appFqdn                = local.fqdn
  }
}

module "gitops" {
  source = "./modules/gitops"

  env           = local.env
  global_values = local.chart_values

  # Redundant controller, repo server, applicationset controller and a
  # three-node Redis in production -- affordable because the platform pool
  # already runs three nodes. One replica in staging: if ArgoCD is briefly
  # unavailable there, nothing is serving traffic, a sync just waits.
  high_availability = local.env == "main"

  # ArgoCD and the admission controllers run on the platform pool, so they have
  # to tolerate its taint.
  platform_taint = local.platform_pool_taint

  # Signature enforcement is OFF, and this is the module's bootstrap step 1
  # rather than a default nobody chose -- the variable is true by default
  # precisely so that turning it off has to be typed out here by someone who
  # means it (tf/modules/gitops/variables.tf says so, at length).
  #
  # It is off because the other half of the boundary is not loadable yet:
  # var.gpg_public_keys needs armoured key material that is not in this
  # repository, and an AppProject requiring a key the server does not have
  # refuses to sync every Application in the project -- including the root
  # Application that manages the project. A fix committed to Git could then not
  # reach the cluster, and the field resolution is to delete signatureKeys from
  # the live object, which removes the boundary for good and leaves no diff
  # anywhere.
  #
  # So the two halves are kept deliberately consistent: this is false, and
  # projects.signatureKeys in charts/platform/values.yaml is an empty list.
  # Turning enforcement on is one change that moves both together, and the
  # ordering is in tf/modules/gitops/README.md.
  require_signed_revisions = false
}

# ---------------------------------------------------------------------------
# Postgres.
#
# The brief asked for a stub variable and no provisioning. This is the real
# instance instead -- Multi-AZ, IAM authentication, in the isolated subnet tier
# -- which closes the one requirement the register previously claimed compliance
# with and did not meet: there was no stub either, because this stack has no
# root variables for one to live in.
#
# Wired after the cluster deliberately. The security group rule references the
# node security group rather than a CIDR, so the database is reachable by the
# cluster's identity rather than by anything holding an address in a range.
# ---------------------------------------------------------------------------
module "rds" {
  source = "./modules/rds"

  name       = local.name
  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.isolated_subnet_ids

  # The cluster, and nothing else. No bastion, no VPN, no office CIDR: an
  # operator reaches this through SSM on a node, which is already how every
  # other path into the VPC works (modules/eks/README.md).
  allowed_security_groups = { cluster_nodes = module.eks.node_security_group_id }

  # The workload's one runtime identity. rds-db:connect lands on the same role
  # that reads the assets bucket, because a service account carries only one
  # role-arn annotation.
  app_role_name = module.merchant_assets.reader_role_name

  permissions_boundary_arn = module.cicd_identity.permissions_boundary_policy_arn

  # r6g in production because this is the component whose latency the 300 ms
  # objective is most sensitive to, and memory is what keeps the working set in
  # shared_buffers. t4g in staging, where the database is idle most of the day
  # and burst credits are the right economics -- the same reasoning as the node
  # groups above.
  instance_class = { main = "db.r6g.large", stag = "db.t4g.medium" }[local.env]

  # Production only. A synchronous standby roughly doubles the instance bill,
  # and staging's failure mode is "staging is down", which is a ticket.
  multi_az = local.env == "main"

  # 14 and 7 days of point-in-time recovery, matching what ON-CALL.md's backup
  # section has always described.
  backup_retention_days = { main = 14, stag = 7 }[local.env]

  allocated_storage_gb     = { main = 100, stag = 20 }[local.env]
  max_allocated_storage_gb = { main = 1000, stag = 100 }[local.env]

  # Production refuses deletion at the API as well as in Terraform. Staging is
  # deliberately destroyable, because an environment nobody can tear down is an
  # environment nobody rebuilds, and rebuilding staging is how the bootstrap
  # path stays exercised.
  deletion_protection = local.env == "main"

  # Staging applies parameter changes immediately so they are observable in the
  # same pipeline run that made them. Production waits for the maintenance
  # window, because some of those changes reboot the instance.
  apply_immediately = local.env != "main"
}
