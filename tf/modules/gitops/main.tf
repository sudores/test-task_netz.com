# ---------------------------------------------------------------------------
# The only two Helm releases Terraform owns, anywhere in this platform.
#
#   1. argo-cd itself, because something has to install the thing that installs
#      everything else.
#   2. the platform chart, once.
#
# Everything else in the cluster is an ArgoCD Application. The reason is not
# taste: a helm_release in Terraform puts cluster state into Terraform state,
# which means cluster drift becomes a terraform plan diff, upgrades become
# applies that need AWS credentials, and a failed release leaves state and
# cluster disagreeing. GitOps already solves all three, so Terraform's job
# stops at the point where ArgoCD can take over.
# ---------------------------------------------------------------------------

locals {
  repo_url = "https://github.com/${var.repository}.git"

  # EKS writes taint effects as NO_SCHEDULE; Kubernetes writes the same thing as
  # NoSchedule. Translated here, next to the only tolerations in this module.
  taint_effects = {
    NO_SCHEDULE        = "NoSchedule"
    NO_EXECUTE         = "NoExecute"
    PREFER_NO_SCHEDULE = "PreferNoSchedule"
  }

  node_selector = { (var.platform_taint.key) = var.platform_taint.value }

  tolerations = [{
    key      = var.platform_taint.key
    operator = "Equal"
    value    = var.platform_taint.value
    effect   = local.taint_effects[var.platform_taint.effect]
  }]

  # Server-level RBAC. Deny by default, three named roles, and group bindings
  # from the IdP. Written out explicitly rather than left to the chart's
  # defaults, because the chart's default is a readonly role for everyone
  # authenticated and that is not a decision to inherit by accident.
  #
  # Rows are scoped by AppProject *name*, and charts/platform now defines three
  # of them: platform-root (the root Application), platform (the add-ons) and
  # platform-tenants (the workloads the pipeline writes). Two consequences that
  # are worth stating because neither announces itself:
  #
  #   1. Renaming a project silently removes human access to it rather than
  #      failing. There is no referential integrity between this string and the
  #      project it names. That is why the add-on project kept the name
  #      "platform" when it was split out, and why a future rename is a change
  #      to this file in the same commit.
  #   2. The rows are written out per project instead of collapsed to
  #      platform*/*. ArgoCD's glob matcher treats "/" as a separator, so the
  #      compact form would work today -- and would silently pick up a fourth
  #      project nobody reviewed, which is the next finding rather than a
  #      convenience.
  #
  # Without the platform-root and platform-tenants rows, a platform admin cannot
  # act on two of the three projects, which breaks the break-glass procedure in
  # charts/platform/README.md during exactly the incident it exists for.
  #
  # Both of the lesser roles get read-only on platform-root and no sync: a
  # release manager needs to see whether the platform itself is healthy before
  # promoting into it, but syncing the root application is how the trust
  # boundary gets reapplied, and that is a platform-admin action.
  #
  # Nothing is written inside the CSV itself but policy rows. Casbin does skip
  # lines beginning with "#", but an authorisation policy is the wrong place to
  # rely on a parser detail that cannot be checked without running the server.
  rbac_policy_csv = <<-CSV
    p, role:platform-admin, applications, *, platform/*, allow
    p, role:platform-admin, applications, *, platform-root/*, allow
    p, role:platform-admin, applications, *, platform-tenants/*, allow
    p, role:platform-admin, repositories, *, *, allow
    p, role:platform-admin, clusters, get, *, allow
    p, role:platform-admin, projects, get, *, allow
    p, role:platform-admin, accounts, get, *, allow

    p, role:release-manager, applications, get, platform/*, allow
    p, role:release-manager, applications, sync, platform/*, allow
    p, role:release-manager, applications, action/*, platform/*, allow
    p, role:release-manager, logs, get, platform/*, allow

    p, role:release-manager, applications, get, platform-tenants/*, allow
    p, role:release-manager, applications, sync, platform-tenants/*, allow
    p, role:release-manager, applications, action/*, platform-tenants/*, allow
    p, role:release-manager, logs, get, platform-tenants/*, allow

    p, role:release-manager, applications, get, platform-root/*, allow

    p, role:developer, applications, get, platform/*, allow
    p, role:developer, logs, get, platform/*, allow
    p, role:developer, applications, get, platform-tenants/*, allow
    p, role:developer, logs, get, platform-tenants/*, allow
    p, role:developer, applications, get, platform-root/*, allow

    g, ${var.rbac_groups.platform_admins}, role:platform-admin
    g, ${var.rbac_groups.release_managers}, role:release-manager
    g, ${var.rbac_groups.developers}, role:developer
  CSV

  argocd_values = {
    global = {
      nodeSelector = local.node_selector
      tolerations  = local.tolerations
    }

    configs = {
      params = {
        # Server-side diffs, so ArgoCD's idea of drift matches what the API
        # server would actually do with the manifest.
        "controller.diff.server.side" = "true"
      }

      cm = {
        # The web terminal is a shell into any pod, authorised by ArgoCD's own
        # RBAC rather than by Kubernetes. On a cluster that processes payments
        # that is a second, weaker authorisation path into every workload.
        "exec.enabled" = "false"

        "admin.enabled" = tostring(var.enable_local_admin)

        # Annotation tracking, not labels: labels are truncated at 63
        # characters, which silently breaks tracking for long app names.
        "application.resourceTrackingMethod" = "annotation"

        "timeout.reconciliation" = "180s"
      }

      rbac = {
        # Empty default = deny. An authenticated user with no group mapping can
        # see nothing.
        "policy.default" = ""
        "policy.csv"     = local.rbac_policy_csv
        "scopes"         = "[groups]"
      }

      # The signature key database, and the reason it is here rather than in
      # Git: this ConfigMap belongs to the argo-cd release, which Terraform
      # owns outright, while the AppProject that *requires* a signature belongs
      # to the self-managed platform chart. The two halves of one boundary
      # therefore have two owners, and the order they are changed in decides
      # whether the cluster still works -- keys first by apply, enforcement
      # second by pull request. README.md has the ordering and the recovery.
      #
      # The combination that cannot happen quietly any more is enforcement with
      # an empty database: see the validations on gpg_public_keys, which refuse
      # the plan instead of leaving a project that can sync nothing and cannot
      # be repaired through Git.
      gpg = {
        keys = var.gpg_public_keys
      }
    }

    controller = {
      replicas = var.high_availability ? 2 : 1
    }

    repoServer = {
      replicas = var.high_availability ? 2 : 1
    }

    applicationSet = {
      replicas = var.high_availability ? 2 : 1
    }

    server = {
      replicas = var.high_availability ? 2 : 1

      # Not internet-facing. There is no ingress for ArgoCD: the delivery path
      # does not need the UI, and an internet-reachable control plane for
      # deployments is a target with nothing to gain from being reachable.
      service = {
        type = "ClusterIP"
      }
    }

    # Redis is the one stateful component. HA means three nodes and
    # anti-affinity, which is why high_availability is tied to the platform
    # pool's size rather than being on by default.
    redis-ha = {
      enabled = var.high_availability
    }

    redis = {
      enabled = !var.high_availability
    }

    # SSO is the intended login path; the connector belongs to whichever IdP
    # the company runs, so dex is off rather than half-configured.
    dex = {
      enabled = false
    }

    notifications = {
      enabled = false
    }
  }
}

# The one artifact in this platform that is not content-addressed.
#
# Everything else is pinned to bytes: actions by commit SHA, base images by
# digest, Terraform modules by ?ref=<sha>, the service image by digest in the
# GitOps overlay. This chart is pinned by *version*, which trusts the chart
# repository to keep 10.20.0 immutable -- and it installs the component that
# can deploy anything to this cluster, so it is the worst place in the
# repository for that trust to live. It is closed as far as it can be closed
# without a network: an exact version, a repository that can be swapped for a
# mirror at the call site, and provenance verification wired and switchable.
# What remains open, and the three ways to actually close it, are in README.md
# under "The chart that is not content-addressed".
resource "helm_release" "argocd" {
  name       = "argo-cd"
  repository = var.argocd_chart_repository
  chart      = "argo-cd"
  version    = var.argocd_chart_version

  # Helm's own provenance check. Off until a publisher key and a `.prov` file
  # are both established -- see var.argocd_chart_signature, which refuses the
  # half-configured form where verification depends on the runner's keyring.
  verify  = var.argocd_chart_signature.verify
  keyring = var.argocd_chart_signature.keyring

  namespace        = var.namespace
  create_namespace = true

  # Fail loudly and roll back rather than leaving a half-installed control
  # plane that the next apply has to reconcile around.
  atomic          = true
  cleanup_on_fail = true
  wait            = true
  timeout         = 900

  values = [yamlencode(local.argocd_values)]
}

# ---------------------------------------------------------------------------
# The platform chart, installed exactly once
# ---------------------------------------------------------------------------

resource "helm_release" "platform" {
  name      = "platform"
  chart     = "${path.module}/${var.chart_path}"
  namespace = var.namespace

  atomic          = true
  cleanup_on_fail = true
  wait            = true
  timeout         = 600

  values = [yamlencode({
    # Account-specific values are merged in rather than listed one by one: see
    # var.global_values for why they cannot simply live in the committed
    # values.yaml.
    global = merge(var.global_values, {
      environment    = var.env
      repoURL        = local.repo_url
      targetRevision = var.target_revision
    })
  })]

  depends_on = [helm_release.argocd]

  lifecycle {
    # The handover, narrowed from `all` to the one attribute that needs it.
    #
    # WHAT NEEDS IGNORING
    # `version` is the chart's own version, read back from the installed
    # release. From the first reconcile onwards ArgoCD moves this chart forward
    # from Git, so a version bump in charts/platform/Chart.yaml is already
    # applied by the time Terraform next runs. Left reconciled, Terraform would
    # race it into a second `helm upgrade` of content ArgoCD has already
    # applied -- and with atomic = true, a failure in that upgrade rolls back,
    # which on objects ArgoCD now owns means Helm pruning live platform
    # resources to restore a revision nobody wanted. That is the failure this
    # ignore buys off, and it is the only one. `version` is not set in the
    # configuration above -- the provider reads it back from the release -- and
    # whether ignoring a provider-computed attribute suppresses that diff was
    # not verified against a running plan from here. If a plan ever does show a
    # version change on this release, the answer is to let the upgrade happen
    # knowingly, not to widen this back to `all`.
    #
    # WHAT MUST NOT BE IGNORED, AND WAS
    # `values` carries the account-specific ARNs in var.global_values -- the
    # External Secrets operator role, the assets reader role, the registry URL.
    # Git does not have them and cannot: they contain an account id. The root
    # Application re-passes them as Helm parameters, which preserves whatever
    # was installed, so with ignore_changes = all a rotated or recreated IRSA
    # role would never reach the cluster at all: Terraform would see the new ARN
    # and ignore it, ArgoCD would keep re-passing the old one, and the only
    # symptom would be the operator failing to assume a role that no longer
    # exists. Nothing anywhere would show drift. Reconciling `values` is
    # therefore not a regression of the handover; it is the half of it that was
    # thrown away with the other half.
    #
    # THE RESIDUAL, STATED HONESTLY
    # This does not make Terraform re-assert the AppProject. The helm provider
    # diffs the release, not the objects in the cluster, so a hand-edited
    # AppProject -- the trust boundary for everything ArgoCD may do -- produces
    # no plan diff here at any setting of ignore_changes, and Terraform only
    # re-renders the chart when something it owns changes. What catches that
    # edit is ArgoCD self-healing the object from Git, which is also the thing
    # being constrained. The control that does not depend on the constrained
    # component is external: an alert on AppProject mutation from the audit log
    # (`authenticator`/`audit` are on in modules/cluster), which is a GitOps and
    # observability change rather than one this module can make.
    #
    # One consequence for incident response, since it changes a guarantee that
    # `all` used to give: a freeze applied by hand to the root Application
    # (suspending it, or clearing its sync policy with the CLI) survived every
    # apply before, and now survives every apply except one that also changes
    # something Terraform owns in `values`. A freeze committed to Git survives
    # both, which is the reason to prefer it anyway.

    ignore_changes = [version]
  }
}
