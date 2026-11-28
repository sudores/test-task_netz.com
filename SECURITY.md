# Security

How this platform is defended, what each control actually proves, and — at the end, at length — what
is not defended at all.

This is a multi-tenant checkout platform: many merchants on one cluster, each on their own domain,
taking payments. That shapes the whole document. The assets worth protecting are the merchants'
money and their customers' card flows, the credentials that can change what runs, and the record of
what happened. Everything below is organised by the path an attacker would take to one of those,
not by product category.

Two framing notes before anything else.

**No infrastructure in this repository has been created.** No `terraform plan`, no cluster, no AWS
account — see the Mock & Non-Execution Register in [`README.md`](README.md). Narrower than the
blanket "nothing has been executed" this used to say, because that was not true: the pipeline has
run, and Trivy, `terraform fmt`, `validate`, `helm template` and the Go tests have all been run
locally at the pinned versions, with results recorded in that register. What has never run is
anything that needs an account or a cluster. So every claim
here is a claim about code, checkable by reading the file cited next to it. Where a control's
behaviour depends on something only a running system can show, it is marked unverified, and
[Unverified claims](#unverified-claims) collects them in one place.

**The repository has one house rule that matters more than any individual control:** a comment that
overstates what its code does is treated as a defect, because the next person believes it. Several
of the controls below are deliberately described as weaker than they look.

---

## The threat model, briefly

Five paths, in rough order of how much they would cost us:

| Path | Where it leads | What is in the way |
| --- | --- | --- |
| Reach the origin directly, past Cloudflare | no WAF, no rate limit, no HSTS — and the ability to choose the `Host` header that binds a request to a merchant | **almost nothing.** The largest gap in the design; see [Gaps](#gaps) |
| Get a workflow to mint AWS credentials | production infrastructure | OIDC trust pinned on four claims, plus a permissions boundary that travels to every role (§[Identity](#identity-no-long-lived-credentials-with-one-exception)) |
| Get arbitrary content onto `main` | ArgoCD reconciles it with `selfHeal: true` | a reviewed pull request, code-owner review, required checks — and a bypass actor that defeats all three for one app (§[Gaps](#gaps)) |
| Get a container to run that we did not build | card data in process memory | digest-only images, allowed registries, Ratify signature verification at admission (§[Admission](#admission-what-the-cluster-refuses-to-run)) |
| Compromise the pipeline, then erase the evidence | an incident nobody can reconstruct | evidence in a stack the pipeline cannot apply, plus a detection layer that fires on the attempt (§[Detection](#detection-the-layer-that-exists-because-everything-else-is-preventive)) |

The brief's baseline — IAM least privilege with GitHub OIDC, IRSA for in-cluster access, secrets in
Secrets Manager, Trivy failing on HIGH/CRITICAL, HTTPS everywhere, Cloudflare WAF in production — is
covered, and each item is named where it belongs below rather than in a checklist. The parts worth
a reviewer's time are the four or five places where the obvious control is not the one that holds.

---

## Identity: no long-lived credentials, with one exception

There are **no IAM users and no access keys anywhere in this platform**. `grep -r aws_iam_user tf/`
returns nothing, and so does `aws_iam_access_key`. Every AWS credential in the system is a
short-lived web-identity session with a one-hour ceiling, obtained by a GitHub Actions job through
the OIDC provider in [`tf/modules/cicd-identity/main.tf`](tf/modules/cicd-identity/main.tf).

That is not only a convention, it is enforced against the pipeline itself. The
`DenyLongLivedCredentials` statement in the same file denies `iam:CreateUser`,
`iam:CreateAccessKey`, `iam:CreateLoginProfile`, `iam:CreateSAMLProvider`,
`iam:CreateServiceSpecificCredential` and `iam:UploadSSHPublicKey` on `*` — and because that
statement is also the body of a permissions boundary (below), it applies to roles the pipeline
creates as well as to the pipeline.

Two roles exist per account, and they are deliberately not one role:

- `zenith-<env>-terraform-exec` — applies the stack. `PowerUserAccess` plus an explicit IAM grant
  scoped to `arn:aws:iam::<account>:role/zenith-<env>-*` and `role/AmazonEKS*`.
- `zenith-<env>-deploy` — builds and publishes. `ecr:GetAuthorizationToken` (which takes no
  resource), push and read on one repository ARN, `ssm:GetParameter` on one parameter, and a deny on
  `ecr:BatchDeleteImage`, `ecr:DeleteRepository`, `ecr:PutImageTagMutability` and
  `ecr:SetRepositoryPolicy`.

The deploy role cannot touch infrastructure, cannot read a secret, and cannot reach Kubernetes —
because deployment is ArgoCD pulling from Git, so there is no cluster credential in CI to steal. The
only Kubernetes administrators are the Terraform exec role and a human break-glass role
(`admin_principal_arns` in [`tf/main.tf`](tf/main.tf)).

`iam:PassRole` deserves a mention because it was the one grant that was quietly too wide. It is now
conditioned on `iam:PassedToService` being one of `eks.amazonaws.com`,
`eks-nodegroup.amazonaws.com` or `ec2.amazonaws.com`. Unconditioned, it authorised handing a
platform role to any service that would take one — including services whose job is to execute code.
IRSA roles are not in that list and do not need to be: a pod assumes one through the cluster's OIDC
provider, which is the role's own trust policy, not `PassRole`.

### The exception, stated plainly

`provider "cloudflare" {}` in [`tf/providers.tf`](tf/providers.tf) implies a long-lived Cloudflare
API token with zone-edit rights. Cloudflare has no OIDC or STS-style federation for API tokens, so
there is no short-lived equivalent to ask for. The platform's claim is therefore "no long-lived
credentials **in AWS**", and the honest version of the sentence has that qualifier in it.

What is written down, in [`tf/modules/edge/README.md`](tf/modules/edge/README.md) under "The
Cloudflare credential this module implies": the token must be zone-scoped rather than
account-scoped (account scope includes creating zones and reading every other zone), the five
permission groups each resource actually needs are tabulated, and the intended delivery is for CI
to read it from AWS Secrets Manager through its OIDC-federated role — so the secret exists in one
account where access to it is an IAM decision with a CloudTrail entry, rather than as a GitHub
secret every workflow could read. Rotation is a quarterly dashboard action with an expiry set on
the token, because rotating it from a pipeline needs a token that can create tokens, which is a
strictly more dangerous credential held in order to avoid a less dangerous one.

**And none of that delivery is built.** `CLOUDFLARE_API_TOKEN` appears in exactly one place in this
repository — a comment in `tf/providers.tf` saying CI injects it. There is no step in
[`.github/workflows/terraform.yml`](.github/workflows/terraform.yml) or in
[`.github/actions/terraform-session/action.yml`](.github/actions/terraform-session/action.yml) that
fetches it, and `tf/modules/secrets` creates the `cloudflare` container but never a value. So today
the design is documented and the wire is missing; an apply would fail at the Cloudflare provider.
It is in [Gaps](#gaps) rather than smoothed over.

One further consequence, because it is the part people miss: the single External Secrets identity
can read that token out of Secrets Manager (§[Secrets](#secrets)). The one long-lived credential in
the platform is also the one a compromised workload is most likely to be able to reach.

---

## The approval gate is an IAM boundary, not a UI setting

The deploy and Terraform trust policies pin four claims at once, in
[`tf/modules/cicd-identity/main.tf`](tf/modules/cicd-identity/main.tf):

```
aud                = sts.amazonaws.com
sub                = repo:ORG/REPO:environment:<env>
job_workflow_ref   = ORG/REPO/.github/workflows/<file>@refs/heads/main
job_workflow_sha   = <commit>            (optional; null by default)
runner_environment = github-hosted
```

The `sub` pin is the load-bearing one. GitHub only puts `environment:<name>` into `sub` when the job
declares `environment:`, and declaring it is what makes GitHub apply that environment's protection
rules before the job starts. So a workflow that tries to skip the approval prompt does not merely
skip a prompt — it receives a token whose `sub` does not match, and AWS refuses the
`AssumeRoleWithWebIdentity` call. The gate is enforced by IAM, in a file under code-owner review,
not only by a setting in a web UI.

**What that pin does not buy.** The claim proves the job *declared* the environment. It says nothing
about whether that environment has any protection rules on it. Required reviewers, a wait timer and
a branch restriction are repository settings, invisible from AWS and unassertable by Terraform. If
nobody configures them, `environment: prod` is a label and there is no approval gate — the IAM pin
only makes the label impossible to skip. A human still has to make the label mean something, and
that configuration is listed in the README register as something set once per environment, together
with the `vars.AWS_DEPLOY_ROLE_ARN` and `vars.AWS_REGION` values the pipeline reads.

The same reasoning is why the health-gate job in
[`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) has `permissions: contents: read` and
**no** `environment:`. Without `id-token` it cannot mint a token at all, and without an environment
its `sub` could never satisfy the trust policy even if some later edit granted it one. The comment
in that job is explicit that the empty `permissions: {}` it replaced was not what was load-bearing.

### `job_workflow_ref` names the file that defines the job

This is the claim people get wrong, and getting it wrong is either an outage or a hole.
`job_workflow_ref` is the path of the workflow file that **defines the job** — not the entrypoint
the run started from. So:

- A **reusable workflow** called with `uses:` defines its own jobs, and those jobs present the
  reusable workflow's path. `deploy.yml` is called by `ci.yml`, so the deploy role trusts both
  files (`var.workflows` in
  [`tf/modules/cicd-identity/variables.tf`](tf/modules/cicd-identity/variables.tf) — `deploy.yml`
  for the per-environment publish, `ci.yml` because a release tag re-tags an already-published
  digest). `StringEquals` against a list is an OR, which is what lets one role serve two files
  without widening anything else.
- A **composite action** runs *inside* the calling job and leaves the claim alone. That is why
  `terraform-session` is a composite action and not a reusable workflow: moving those steps into a
  reusable workflow would silently require an IAM change in another directory. The action's own
  header says so.

Two more things about this pin. The ref is anchored to `refs/heads/main`, so a workflow added on a
side branch cannot assume the role even with the right environment. And trusting a path that is not
in the tree is a **pre-authorised slot** — a live, assumable role waiting for whoever creates that
file first, which fails nothing while the slot sits open. IAM cannot see that; Terraform can,
because the workflow files and the trust policy are in the same commit, so there is a
`fileexists()` precondition on each role that turns it into a plan error. That is a control against
the sequencing accident, not against an attacker: anyone who can edit the trust policy can edit the
precondition.

`job_workflow_sha` — the exact bytes of the workflow file — is implemented and defaults to `null`.
Enabling it means every workflow change becomes merge-then-apply, and the role that applies IAM is
itself pinned, so the pipeline cannot update its own pin. That needs the break-glass path to be
operational first.

`runner_environment = github-hosted` costs nothing here because the platform runs nothing
self-hosted ([ADR 0009](docs/decisions/0009-github-hosted-runners.md)), and it closes a path that
leaves no trace in Git: a self-hosted runner sees the OIDC token in its own filesystem, so whoever
can register a runner for the repository can mint the role's credentials without touching any code.

---

## The permissions boundary, and the escalation it closes

The strongest preventive control in the repository, and the one whose cost is easiest to understand
once you see what it replaced.

**The hole.** The previous version of this module attached its deny statements to
`aws_iam_role.terraform_exec`'s ARN alone. That role could `CreateRole` `zenith-prod-anything`,
`AttachRolePolicy` `AdministratorAccess` to it, and assume it — three API calls, after which every
deny in the file was behind the attacker, because it was attached to a role they no longer needed. A
deny that lives only on the role that happens to be compromised is a deny the attacker walks around.

**The fix**, all in [`tf/modules/cicd-identity/main.tf`](tf/modules/cicd-identity/main.tf):

1. One `aws_iam_policy_document.non_negotiable_denies` is used twice — as part of the exec role's
   inline policy, and as the body of a managed policy `zenith-<env>-platform-boundary`.
2. Every role the stack creates carries that boundary as `permissions_boundary`. `tf/main.tf` wires
   `module.cicd_identity.permissions_boundary_policy_arn` into `modules/cluster` (which passes it to
   the upstream EKS module's three roles as `iam_role_permissions_boundary`,
   `node_iam_role_permissions_boundary` and per node group), `modules/secrets` and `modules/assets`.
   Those modules declare the input as **required with a validation**, not optional-with-a-null —
   deliberately, so a missing boundary is a plan-time missing argument rather than an `AccessDenied`
   half way through an apply.
3. `DenyCreatingRolesOutsideTheBoundary` conditions `iam:CreateRole`, `iam:PutRolePolicy`,
   `iam:AttachRolePolicy` and `iam:PutRolePermissionsBoundary` on
   `iam:PermissionsBoundary` equalling this exact policy ARN. The escalation chain now stops at step
   two with a boundary in place, and at step one without one.
4. `DenyRemovingTheBoundary` refuses `iam:DeleteRolePermissionsBoundary`, and
   `DenyRewritingTheBoundaryPolicy` refuses every version-editing action on the boundary's own ARN.
5. `DenyAssumingOtherRoles` denies `sts:AssumeRole` on `*` as the chain's last hop. The comment is
   careful that this is not sufficient alone: a role created with a trust policy naming this
   account's GitHub OIDC provider is assumed with `AssumeRoleWithWebIdentity`, evaluated against
   that role's trust policy rather than against this deny. The boundary condition is what covers
   that path; this statement covers the simple one and costs nothing.

`CreateRole` itself is deliberately **not** denied — this stack's job includes creating roles. What
makes a created role safe is the boundary condition, not a ban. `CreateServiceLinkedRole` is also
absent, because a service-linked role cannot carry a boundary at all, so denying it would mean no
EKS; and it is not a path to anything, since its trust policy names one service.

### What the boundary costs

Stated here rather than discovered during an incident, which is also how the module's own comment
puts it:

- **It is `Allow *` minus the denies.** `data.aws_iam_policy_document.boundary` composes the deny
  document with one `AllowWhatTheDeniesDoNotRefuse` statement on `*`/`*`. So it buys **inheritance
  and non-detachability**, not a narrower allow surface. A bounded role with `AdministratorAccess`
  attached still holds admin minus the denies — enough to delete this platform. It is not enough to
  erase the record of having done so, to mint a credential that outlives the session, to reach the
  recovery path, or to un-pause deploys.
- **The pipeline cannot edit it.** Changing any deny is a break-glass apply by a human with the role
  in `tf/s3_state`. That is the correct direction for a control whose purpose is to survive the
  compromise of the pipeline, and it is why the document names classes of action rather than
  individual resources.
- **A managed policy is capped at 6,144 characters** of JSON and a role carries exactly one
  boundary. The document is inside that but not far inside it. If it ever stops fitting, the choice
  is to drop a statement or to repeat the denies per role — and a deny repeated by hand in several
  places is a deny that will eventually disagree with itself.
- **The pause switch cannot be created by the pipeline.** `DenyUnPausingDeploys` denies
  `ssm:PutParameter` on the toggle's ARN, and creation is a `PutParameter` too. Consistent with a
  human first apply, but it means putting the parameter back after a deletion is a break-glass
  operation.

The rest of the deny document is organised by what it protects: state (`*-tfstate-*` bucket
configuration, and `s3:DeleteObjectVersion` so history cannot be erased independently of the Object
Lock window), the account log bucket (append-only: the pipeline keeps encryption, lifecycle and
policy because it owns them, and loses delete — with an explicit note that a role which can rewrite
a lifecycle rule can expire the logs tomorrow, and that closing *that* properly means moving the
bucket into the bootstrap stack), the CloudTrail evidence bucket (`s3:Put*` and `s3:Delete*` as
wildcards, because a role that can write into a trail bucket can forge the record as well as erase
it, and a forged audit log is worse than none), the two pipeline roles' own trust policies and
inline policies, the break-glass role (`iam:*` denied on it), and `organizations:*` / `account:*`.

---

## Detection: the layer that exists because everything else is preventive

[`tf/modules/detection/`](tf/modules/detection/) exists for two reasons, both worth stating.

**First: every other control in this platform refuses.** A permissions boundary, a bucket policy, a
Gatekeeper constraint and an OIDC trust condition all work by saying no — which means that when one
of them is bypassed (a boundary not yet applied to a module's role, an identity nobody expected to
exist), the bypass is **silent**. There was no trail in the account, no detector and no alarm.

**Second — and this is the part that is genuinely instructive — the old deny boundary was the reason
detection did not exist.** The previous `DenyAuditTampering` statement denied
`cloudtrail:UpdateTrail` and `cloudtrail:PutEventSelectors` on `*`. It read as a stronger control.
What it actually did was make a trail with data event selectors impossible to create, because
creating one requires exactly the call the deny refused. The only way to satisfy the deny was to own
no detection. A deny that forbids building the thing it defends defends empty space.

The current statement, now `DenyStoppingOrErasingDetection`, denies stopping and erasing rather than
configuring: `DeleteTrail`, `StopLogging`, `DeleteEventDataStore`, `DeleteDetector`,
`ArchiveFindings`, the Config equivalents, `access-analyzer:DeleteAnalyzer`. The honest claim is
narrow and the module says it in those words: *detection cannot be blinded quietly, and the history
up to the moment somebody tries is not editable by anybody in this account.* The pipeline can still
narrow its own trail's selectors or disable a detector feature — and every one of those changes is
itself a management event, already delivered to a bucket the role cannot write to or erase.

What is built:

- **An account CloudTrail**, multi-region, with `enable_log_file_validation` so a modified or removed
  log file is detectable rather than merely unlikely. Advanced event selectors cover management
  events (reads included — reconnaissance is all reads, and they are the cheapest events CloudTrail
  has) and S3 object-level events, with the trail's own bucket excluded by `not_starts_with` because
  otherwise each delivered log file is a data event that produces another log file.
- **The bucket and its KMS key live in [`tf/s3_state/evidence.tf`](tf/s3_state/evidence.tf)**, the
  bootstrap stack a human applies, in the same account. The platform stack never writes to it —
  CloudTrail delivers as a service principal — and the pipeline's boundary denies every write and
  delete against it by name, with the bucket policy refusing the same thing from the resource side.
  A customer-managed key rather than SSE-S3 specifically so that *reading* the audit log needs
  `kms:Decrypt` and is itself an auditable event.
- **GuardDuty**, with features expressed as five booleans named after what they watch
  (`object_access`, `cluster_audit`, `volume_malware`, `node_runtime`, `function_network`) so a
  caller choosing what to pay for need not know GuardDuty's vocabulary. Production gets all five;
  staging drops the two billed per node-hour and per GB scanned, and disabled features are written
  out as `DISABLED` rather than omitted so a staging plan says which protections are off.
- **EventBridge rules into SNS**, not a CloudWatch Logs destination. Logs would make management
  events queryable with Insights and bills per GB for *everything the trail logs*, including the
  high-volume S3 data events. The accepted consequence: investigating something that already
  happened means Athena over the bucket. Topic policies carry an `aws:SourceAccount` condition, so
  the topic is not a confused deputy for another account's rules.

### Why half the rules are in us-east-1

This is the detail that silently breaks most homegrown IAM alarms. **IAM, STS and Organizations are
global services: their CloudTrail events are emitted in us-east-1, and EventBridge only sees events
in the region they were emitted in.** A `CreateRole` alarm created in eu-central-1 is well-formed,
deploys cleanly and never fires once. So the module takes a second provider
(`aws.global_events`, aliased to us-east-1 in `tf/providers.tf`) and the two identity rules —
`identity-escalation` and `break-glass-used` — live there with their own SNS topic, because an
EventBridge target must be in the rule's own region.

The trail already records these events; `include_global_service_events` puts them in the bucket. The
us-east-1 rules are about *alerting*, so removing them loses nobody being told, not the history.

Two deliberate choices in the rules themselves. The escalation rule matches `CreateRole` and
`AttachRolePolicy` even though the pipeline calls them on most applies — because with the boundary
in place a refused call is also an event, CloudTrail records `AccessDenied`, and this rule matches
it. "An alarm that fires on both the legitimate apply and the attempted escalation is one somebody
has to tune; an alarm that fires on neither is one somebody has to apologise for." And the tamper
rule includes `UpdateTrail`, `PutEventSelectors` and `UpdateDetector`, which the pipeline is allowed
to call — those three are precisely the ones the deny boundary cannot refuse without refusing to
build the trail, so an alarm is the only control left on them.

**AWS Config is deliberately absent**, and the module says so explicitly rather than leaving an
omission that looks like forgetfulness — because the deny boundary names Config actions, which would
otherwise read as a claim that Config exists. The cost argument, the trigger for revisiting, and the
"changed items only, not all supported types" shape are all written out there.

One honest limit on the alerting path: an SNS email subscription is created in
`PendingConfirmation` and stays there until a human clicks a link. Terraform reports it created
either way, so "the alert topic has a subscriber" is a claim the configuration cannot make — only
that it asked for one. The module's own comment says this.

---

## Secrets

Secrets Manager, read into the cluster by External Secrets Operator over IRSA. Nothing is in Git.

[`tf/modules/secrets/main.tf`](tf/modules/secrets/main.tf) creates secret **containers** and never
an `aws_secretsmanager_secret_version`. So no secret material is in the configuration, in a plan or
in state — values are written out of band, by a human with break-glass access or by whatever issues
them. That is the part most designs get wrong by committing a sealed secret and calling it solved.

The containers are `zenith-<env>/checkout` and `zenith-<env>/cloudflare`, encrypted with a dedicated
customer-managed key with annual rotation. The key is dedicated for one useful property:
**key-level revocation** — disabling it makes every platform secret unreadable immediately,
cluster-wide, without touching IAM or the secrets themselves.

The operator's IRSA role trusts exactly one subject,
`system:serviceaccount:external-secrets:external-secrets`, with `aud = sts.amazonaws.com`. Its
policy grants `GetSecretValue` and `DescribeSecret` on the **individual secret ARNs**, not a prefix
wildcard — a wildcard would mean the next secret anyone creates in the account is readable by the
cluster by default. `kms:Decrypt` is conditioned on `kms:ViaService = secretsmanager.<region>`, so
the role cannot use the key directly.

In the cluster, [`gitops/apps/checkout/overlays/prod/secretstore.yaml`](gitops/apps/checkout/overlays/prod/secretstore.yaml)
is a **namespaced `SecretStore`**, not a `ClusterSecretStore`: a cluster-scoped store is usable from
any namespace by anything that can create an `ExternalSecret`. It has no `auth` block, which is not
an omission — without one, External Secrets uses its own controller identity, which is the point.
`ClusterSecretStore` and `ClusterExternalSecret` are on the tenant AppProject's
`clusterResourceBlacklist`, so one cannot arrive from Git at all, and the Gatekeeper constraint
refuses an `ExternalSecret` that merely *references* one — the half a project list cannot see,
because the reference lives inside the object.

The `ExternalSecret` exists, wired and unused: the checkout service reads no secret yet because
Postgres is a stub. It will populate a Secret nothing mounts. That is in the README register.

**The structural weakness here is the single cluster-wide identity, and it is in
[Gaps](#gaps).**

---

## Supply chain

The rule is that a version which can move will move, so nothing floats without a reason written
down. [`docs/supply-chain-pins.md`](docs/supply-chain-pins.md) is the whole inventory: what each
pin is, how it was resolved, and the exceptions.

| Layer | Pinned to | Enforced by |
| --- | --- | --- |
| GitHub Actions | 40-character commit SHA, version in a trailing comment | a blocking grep in `validate.yml` |
| Base images | `@sha256:` digest, including the `# syntax=` Dockerfile frontend | the same grep |
| Public Terraform modules | `?ref=<40-hex>` on a `git::` source | the same grep |
| Providers | exact `= x.y.z` in `tf/versions.tf` | version constraints only — **no lock file**; see below |
| Helm charts | exact version in `charts/platform/values.yaml` and `modules/gitops` | `scripts/check-manifests.py`, a blocking job |
| The service image | digest in the GitOps overlay, asserted after push | `deploy.yml` |

The pin audit is three greps, and the point is that they run as a **blocking job** in
[`.github/workflows/validate.yml`](.github/workflows/validate.yml) — so the promise in
`docs/supply-chain-pins.md` is machine-enforced rather than aspirational. A tag is a pointer the
publisher can move, and an action runs with the permissions of the job that calls it; three of the
pinned actions publish *annotated* tags, so the dereferenced commit is what the table holds, because
pinning the tag object's SHA pins something `uses:` cannot resolve.

### Build once, promote by digest

The whole pipeline shape follows from one rule: the artifact is built exactly once, and everything
afterwards is a decision about where those exact bytes may run. A rebuild is a different artifact
however identical the source.

[`.github/actions/build-image/action.yml`](.github/actions/build-image/action.yml) builds to a local
OCI archive with `--provenance=false --sbom=false`, because buildx would otherwise wrap the image in
an attestation manifest and change its digest. Nothing in the composite action pushes: the output is
a file, which is what keeps the scan honest — the bytes examined are the bytes produced, with no
registry, no tag resolution and no local image store in between.

Promotion uses `crane push`, which preserves the manifest byte for byte, and then **asserts digest
equality after the push**:

```bash
pushed="$(crane digest "${REPOSITORY}:${tag}")"
if [ "${pushed}" != "${EXPECTED}" ]; then ... exit 1; fi
```

That is not ceremony. If any step ever converted the format, the digest would change silently and
the claim that production runs what staging tested would quietly stop being true. ECR repositories
use immutable tags, so a re-run is a no-op when the digest matches and a hard failure when it does
not — two different builds of one commit being a genuine problem rather than something to overwrite.

### Trivy, and the line that mattered

Trivy fails the build on **HIGH or CRITICAL** with `exit-code: 1` and `ignore-unfixed: false`, in
`build-image` (shared by `ci.yml` and `validate.yml`, so a pull request scans exactly what merging
it will scan) and in three further passes in `validate.yml`: a repository-wide `trivy fs`, the
Terraform pass after `init`, and a pass over the rendered manifests.

The configuration lives in [`.trivy.yaml`](.trivy.yaml) rather than in workflow flags, for a reason
that generalises: *a reviewer cannot see what was excluded from a scan by reading a workflow file,
and everything that weakens a scan should be visible in a diff.*

One line in that file is worth the whole section. `misconfiguration.terraform.exclude-downloaded-modules`
used to be `true`, with a defensible-sounding argument — public modules are pinned by commit, they
are not ours to fix, and scanning them makes our pass/fail a function of upstream's backlog. What
that argument hid: the finding it excluded was *one* finding, and it was the cluster's Kubernetes API
endpoint, realised inside the downloaded `terraform-aws-eks` module from inputs our wrapper passes.
A scanner configured not to see the thing it exists to find is worse than no scanner, because it
reports success. It is now `false`, and the noise is accepted rather than silently re-excluded: the
gate stays HIGH/CRITICAL only, and an accepted third-party finding goes in `.trivyignore` with an
AVD id, a one-line reason and an expiry, where CODEOWNERS sees it.

The paired fix matters as much: `scan.skip-dirs` was `**/.terraform`, which also skipped
`.terraform/modules` — the only place a downloaded module's Terraform exists — and so undid
`exclude-downloaded-modules: false` from a setting that looks unrelated. It is now narrowed to
`**/.terraform/providers` and `**/.terraform/plugins`.

An earlier version of this paragraph claimed that none of it does anything in the `fs` pass, because
downloaded modules only exist on disk after `terraform init`. **That was wrong, and it was measured
wrong in both directions before being corrected here.** Trivy's Terraform scanner fetches remote
module sources itself, `git clone`-ing them into its own cache — no `init` required. With network, the
repository-wide `fs` pass lists
`git::https:/github.com/terraform-aws-modules/terraform-aws-eks.git?ref=25c846a3…/node_groups.tf`
among its scanned targets and raises a finding from inside it; with `--network none` it logs
`Failed to load module. Maybe try 'terraform init'?` and that finding disappears while the
first-party ones remain. The CI failure that prompted the check is itself the proof: the `supply
chain` job's `fs` step exited 1 on a finding its own configuration said that step could not see.

So the pipeline is better than it was documented to be, and the `iac` job's post-`init` pass earns
its place for a different reason than the one previously given: after `init` the module set is
resolved locally and deterministically, rather than re-cloned over the network on every scan.

Which exposes a quieter problem, recorded because it is the same shape as the defect above. Upstream
coverage in the `fs` pass is **silently network-dependent**: on a runner that cannot reach
github.com, Trivy logs the error, carries on, and still exits 0 if first-party Terraform is clean.
The gate degrades from "sees upstream" to "first-party only" without failing — exactly what
`exclude-downloaded-modules: true` did, triggered by egress policy instead of a config line. The fix
is a step that fails on `Failed to load module` rather than trusting a green exit.

A caveat on the finding itself, because this is a document that is going to be read against the
code: the comment in `.trivy.yaml` describes the API endpoint as public to `0.0.0.0/0` in the
present tense, and `tf/modules/cluster/variables.tf` now defaults `endpoint_public_access` to
`false` with paired validations that refuse an enabled endpoint and an empty CIDR list. The comment
is stale relative to its own code; the scanner setting it argues for is still right.

### The lock file, which used to be the gap here

This section described `tf/.terraform.lock.hcl` as not committed, leaving version constraints as the
only provider pin — trusting the registry to keep a published version immutable, which is exactly
the trust a lock file's `h1:`/`zh:` hashes remove. It also said `validate.yml` reported its absence
as a `::notice::` rather than a failure, and that the notice would become a hard failure in the same
change that committed the file.

Both halves have happened. `terraform providers lock -platform=linux_amd64 -platform=darwin_arm64`
was run for both roots, so `tf/.terraform.lock.hcl` (7 providers) and
`tf/s3_state/.terraform.lock.hcl` (1) are committed with multi-platform hashes, and `validate.yml`'s
check is now a hard failure on either root rather than a notice. `terraform.yml` passes
`-lockfile=readonly`, so a provider that does not match a recorded hash stops the run instead of
being silently re-resolved.

Kept as a section rather than deleted because the reasoning is the transferable part: a gate that
warns about a known gap trains people to ignore it, so the notice was only defensible for as long as
the gap was real.

### What is still open

Named in `docs/supply-chain-pins.md` and worth repeating because it is the largest remaining
supply-chain gap: **add-on container images are referenced by tag, not digest.** The charts
reference their own images, we do not control those references, and there is no chart-digest
equivalent to a Terraform lock file in ArgoCD. The compensating controls are exact chart versions
and `trivy-operator` rescanning what is actually running. The real fix is mirroring the charts into
our own OCI registry and pinning digests there.

---

## Signatures, and what each one actually proves

There are two signature checks on commits. **They are not two trust roots**, and the distinction
decides what a compromise of each one buys.

**1. The PR-time allow-list** —
[`.github/workflows/commit-signatures.yml`](.github/workflows/commit-signatures.yml). It asks
GitHub, for every commit under review, whether `verification.verified` is true and whether
`committer.login` is in [`.github/allowed-signers`](.github/allowed-signers).

The field choice is the whole check. GitHub derives both `author` and `committer` from email
addresses in the commit object, but they answer different questions: the author is whoever the
commit *says* wrote the change, and `git commit --author` sets it to anything — including the
`<id>+<login>@users.noreply.github.com` address of an allow-listed account, which is derivable from
a public profile. Sign that commit with your own key and the API returns `verified: true` alongside
an `author.login` naming somebody else. **An allow-list keyed on the author admits any signer
willing to type one flag.** It is keyed on `.committer`, which is the account whose registered key
GitHub actually checked; a null committer is a rejection, not a fallback to the author. The author
is printed and never checked, because a commit whose author is allow-listed and whose committer is
not is what an attempt on this check looks like.

Three further properties worth noting. It runs on `pull_request_target`, so the definition that
executes is the one on the **base** branch — a check that a pull request can edit is a check a pull
request can disable. It never checks out any code at all, not the base and not the head, and
requests read-only permissions, which removes the documented way to misuse that trigger. And an
empty allow-list **fails closed**: an empty list must not mean "anyone".

**2. ArgoCD's `signatureKeys`** — `projects.signatureKeys` in
[`charts/platform/values.yaml`](charts/platform/values.yaml), pinned to `4AEE18F83AFDEB23`, GitHub's
published web-flow key. Being precise about this matters because it is easy to overclaim: a commit
signed with that key was created through GitHub's own API or web UI. It conveys **no authorship at
all** — every web-UI commit by anybody is signed with that one key. It is tamper-evidence about the
*path* a commit took, not a second opinion about who wrote it.

What it does buy, and it is not nothing: **a commit pushed over Git with a stolen deploy key cannot
satisfy it**, and neither can a compromised repo-server rewriting history. That property is why the
promotion commit is created through the Contents API, and it is why a deploy key was rejected as the
ruleset bypass identity (see [`.github/rulesets/README.md`](.github/rulesets/README.md)).

So: authorship is answered by check 1, and that is GitHub's word. Path integrity is answered by
check 2, and that is also GitHub's word. **One trust root, observed twice.** Making it two needs a
signing key GitHub does not hold — which means a key to store, rotate and leak — and this platform
chose no key over independent authorship. That is the trade, not an oversight.

> A contradiction a reviewer should know about: the header comment in `.github/allowed-signers`
> currently says "Two checks, two trust roots, and a compromise of either one alone does not get a
> commit deployed." That is the overclaim `charts/platform/values.yaml` was written to correct. The
> values file is right; the allowed-signers header needs fixing.

### Image signatures

[`.github/workflows/deploy.yml`](.github/workflows/deploy.yml) signs with **keyless cosign**: the
identity in the certificate is this workflow at this ref, issued against GitHub's OIDC token. There
is no private key to store, rotate or leak, and the resulting statement — "signed by this
repository's deploy workflow" — is more useful than "signed by a key somebody had", because a key
can be copied off a runner and a per-job Fulcio certificate cannot.

The in-pipeline `cosign verify` immediately afterwards is **a smoke test, not provenance**, and the
workflow says so in the step itself. It proves the signature this job made eleven lines earlier is
in the registry, fetchable by digest, and carries the expected certificate identity — so a broken
signing step, a misconfigured OIDC issuer or a push that silently dropped the signature fails on the
deploy that caused it. It proves nothing about provenance: whoever can make the signature can make
it verify. Verification is only worth something where the verifier is a different party from the
signer.

That verifier is **Ratify at admission**
([`gitops/platform/ratify/verifier.yaml`](gitops/platform/ratify/verifier.yaml)), with
`certificateIdentity` set to
`https://github.com/zenith-ai/checkout-platform/.github/workflows/deploy.yml@refs/heads/main` and
`certificateOIDCIssuer` pinned. Both are matched **literally**, not as regular expressions — the
field pair is `certificateIdentity` / `certificateIdentityRegExp`, mirroring cosign's
`--certificate-identity` / `--certificate-identity-regexp`. So the unescaped dots are dots and the
absence of anchors is not a gap. The file carries a warning not to "make it a pattern": moving the
value to the RegExp field without escaping and anchoring would widen it to the same workflow at any
ref — a tag, a branch, a pull-request merge ref — because `@` would no longer be followed by an end
anchor. The same bug was real in `deploy.yml`'s own `cosign verify`, which previously used
`--certificate-identity-regexp` with unescaped dots and no end anchor.

`tLogVerify: true`, so a signature must have been published to Rekor: an attacker who steals a
signing identity cannot use it invisibly.

Together with the deploy role's trust policy, which pins the same workflow file, the loop closes:
only that workflow can publish to the registry, and only that workflow's signature is accepted by
the cluster.

---

## Admission: what the cluster refuses to run

Two mechanisms, chosen for different jobs.

**Pod Security Admission** does the pod-hardening rules, per namespace, by label, in
[`gitops/platform/namespaces/namespaces.yaml`](gitops/platform/namespaces/namespaces.yaml).
`restricted` everywhere except the two namespaces that provably cannot run under it —
`trivy-system`, whose scan Jobs mount image layers, and `observability`, whose OTel collector
DaemonSet reads container logs from the host filesystem — each labelled `baseline` with
`audit: restricted` and `warn: restricted` so the gap is visible rather than forgotten. Namespaces
are declared rather than left to `CreateNamespace=true` precisely because an implicitly created
namespace has no labels, and the labels are the enforcement.

**Why PSA rather than reimplementing the same rules in Gatekeeper**, since the question comes up:
PSA runs **in the API server**, not in a webhook, so it cannot fail open when Gatekeeper is
unavailable. Writing the same rules as constraints would mean two sources of truth where the webhook
copy is the weaker one. Gatekeeper is therefore used only for what PSA cannot express — provenance,
signatures, resource hygiene, ownership labels, role references, secret paths. That argument is in
[`policy/README.md`](policy/README.md).

**Gatekeeper**, in [`policy/`](policy/), with `enforcementAction: deny` on every constraint — not
`dryrun`, which records violations and admits them and is the right way to *introduce* a constraint
but the wrong default to leave behind, because nobody reads the audit results:

| Constraint | What it refuses |
| --- | --- |
| `checkout-images-by-digest` | an image reference without `@sha256:` |
| `checkout-images-from-ecr` | anything not matching `^[0-9]{12}\.dkr\.ecr\.[a-z0-9-]+\.amazonaws\.com/zenith/[a-z0-9-]+@sha256:[0-9a-f]{64}$` — anchored at both ends, because without the leading `^`, `evil.example/123456789012.dkr.ecr…` matches |
| `checkout-images-signed` | **Pod** only, deliberately: a constraint on `Rollout` alone is satisfied by the manifest ArgoCD applies and says nothing about the pod a controller creates afterwards, and the pod is what runs |
| `checkout-resources-declared` | a workload with no requests and limits |
| `checkout-ownership-labels` | a workload missing `app.kubernetes.io/name`, `part-of` or `zenith.ai/environment` — on the workload, not the pod, so the rejection points at the object a human can edit |
| `checkout-secret-paths` | an `ExternalSecret` naming a remote key outside `zenith-prod/checkout` / `zenith-staging/checkout`, plus `dataFrom.find` and any `ClusterSecretStore` reference |
| `no-cluster-admin-bindings` | **cluster-wide**: a binding to `cluster-admin` or `system:masters`, or any grant to `system:authenticated`, `system:unauthenticated` or `system:anonymous` |

### Why the image constraints are scoped to one namespace

This looks like an oversight and is not. **Upstream Helm charts reference their images by tag** —
Gatekeeper, External Secrets, Argo Rollouts and the VictoriaMetrics stack all do. A cluster-wide
digest-only constraint would reject every one of them, which means it would reject the platform
itself, *and the usual response to a constraint that breaks the platform is to delete the
constraint*. A constraint that exists is worth more than a constraint that was correct for a week.

So the scope is `checkout`, and what stands in for it on the platform side is exact chart versions
plus `trivy-operator` rescanning running workloads. It is weaker than digest pinning and it is the
trade that was made.

`no-cluster-admin-bindings` is the mirror image of that argument, which is why it is cluster-wide:
no chart in `charts/platform/values.yaml` binds `cluster-admin` or grants anything to
`system:authenticated`, so there is no breakage to trade against and no reason to leave the rest of
the cluster uncovered. `exemptBindings: []` is written explicitly rather than omitted — the day a
legitimate binding needs one, the exemption should be a named entry in a reviewed commit, not a
deleted constraint. `admin` and `edit` are deliberately *not* in the denied list, with the reason
given in the file: whether one of the six upstream charts creates such a binding in its own
namespace could not be established without rendering them, and the cost of being wrong is the
platform failing to install.

### ArgoCD's own trust boundary

Three AppProjects rather than one, in
[`charts/platform/templates/appproject.yaml`](charts/platform/templates/appproject.yaml) and
`values.yaml`, because the root, the add-ons and the workloads need three different privileges and a
single project grants every Application the union — and the union is cluster-admin, since an
Application that may write a `ClusterRoleBinding` into any namespace can grant itself anything.

- `platform-root` — writes AppProjects, Applications, ApplicationSets and one ServiceAccount.
  `clusterResourceWhitelist: []`.
- `platform` (add-ons) — the one project that genuinely needs cluster-scoped write access, with the
  kinds enumerated and derived add-on by add-on in `charts/platform/README.md`. `argocd` and
  `kube-system` are **absent** from its destination namespaces: an add-on that could write to
  `argocd` could replace `argocd-rbac-cm`.
- `platform-tenants` — the only path the pipeline writes to, and therefore the one that has to be
  narrow. One destination namespace, nine permitted namespaced kinds,
  `clusterResourceWhitelist: []`, plus a redundant-by-design `clusterResourceBlacklist` as a
  tripwire that survives somebody adding a line to the whitelist. `Secret` and `ServiceAccount` are
  absent from the whitelist, so a Secret committed to this repository is refused **by omission**,
  which cannot be defeated by adding a kind.

Two mechanics decide what those lists do, and both were got wrong by the single project they
replace: ArgoCD chooses the list by the **resource's** scope, not by what the manifest asks for (so
`ClusterRole` in a `namespaceResourceBlacklist` was a no-op), and `destinations` is checked against
every resource's namespace as well as the Application's own. `scripts/check-manifests.py` runs as a
blocking job and is the check that would have caught `clusterResourceWhitelist: {group: "*", kind: "*"}`.

`selfHeal: true` and `prune: true` together mean ArgoCD is the only author. The cost is named where
it is paid: **`kubectl delete` does not contain an attacker whose manifest is in Git** — ArgoCD puts
it back within the reconciliation interval. Containment is therefore stopping the application
controller, documented in `charts/platform/README.md`, and the committed `syncPolicy.automated.enabled`
toggle is the *reviewed* freeze that follows.

Also hardened, in [`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf): `exec.enabled = false`
(the web terminal is a shell into any pod authorised by ArgoCD's RBAC rather than Kubernetes', which
on a cluster that processes payments is a second, weaker authorisation path into every workload),
`policy.default = ""` so an authenticated user with no group mapping sees nothing, the ArgoCD server
as `ClusterIP` with no ingress, and the Rollouts dashboard disabled because it is a second way to
promote and abort outside ArgoCD's RBAC.

---

## The edge, and HTTPS everywhere

[`tf/modules/edge/main.tf`](tf/modules/edge/main.tf), Cloudflare provider v5:

- `ssl = "strict"` — Cloudflare validates the origin's certificate. The weaker `full` encrypts to
  the origin but accepts any certificate, which makes the hop authenticated-*looking*.
- `always_use_https = on`, `min_tls_version = 1.2`, `tls_1_3 = on`.
- HSTS with a one-year `max-age`, `include_subdomains`, `nosniff`, and **`preload = false`** on
  purpose: getting a domain out of the preload list is slow, and this is a multi-tenant zone where a
  merchant subdomain could be served by something not ready for enforced HTTPS.
- At the origin, [`gitops/apps/checkout/base/ingress.yaml`](gitops/apps/checkout/base/ingress.yaml)
  declares `listen-ports: '[{"HTTPS": 443}]'` — not an HTTP-to-HTTPS redirect. **There is no port 80
  listener at all**, so there is nothing to downgrade and nothing to misconfigure later into serving
  plaintext — and `ssl-policy: ELBSecurityPolicy-TLS13-1-2-2021-06`, because the origin must not
  accept what the edge would not offer. That assumption is exactly what breaks the day somebody
  reaches the origin directly.

**WAF managed rules in production only** (`waf_enabled = local.env == "prod"`), which is what the
brief asks for. The Cloudflare Managed Ruleset id is pinned; the OWASP Core Ruleset is deliberately
not deployed, because its id could not be verified against Cloudflare's documentation and because
the CRS at default paranoia in front of a JSON checkout API blocks legitimate requests. It belongs
behind a tuning pass with real traffic.

**The rate limit is in both environments** — 300 requests per 60 seconds per `ip.src` + `cf.colo.id`
— and `var.rate_limit` is `nullable = false` with a default, so there is deliberately no way to
express "no rate limit". Staging used to pass `null`, which meant the environment running
production's identical bytes ran them with the throttle taken out. An unthrottled byte-for-byte
replica of a checkout API is the best place in the world to develop an exploit, and it was a quiet
default rather than a decision anybody made. A permissive environment is still expressible — a large
`requests_per_period` says so in a number a reviewer can see — and an absent one is not.

Per-IP keying is the blunt instrument, named as such: right for scripted abuse, wrong for a merchant
behind one corporate NAT. A per-merchant key needs real traffic data to pick thresholds.

**Operational endpoints.** `/metrics` and `/version` are internet-facing because they share a
hostname with the API, and they are not harmless: `/metrics` carries the running image digest as a
label and `/version` the git revision, so between them they tell an unauthenticated caller which
build is live and therefore which published CVEs to read. `operational_paths` splits them by what
can actually be refused:

- **`/metrics` is blocked** at the edge, in the custom-rules phase which runs before the managed
  phase and before rate limiting. It is scraped in-cluster
  ([`gitops/apps/checkout/base/scrape.yaml`](gitops/apps/checkout/base/scrape.yaml)), so nothing
  legitimate reaches it from the internet. Matching is `starts_with`, not `eq`, so `/metrics/` and
  `/metrics/anything` are caught too.
- **`/version` is throttled, not blocked** — 30 per 60 seconds. It is deliberately public:
  `scripts/healthgate.sh` probes it *through the edge* from a GitHub runner on every deploy, which
  is what keeps cluster credentials out of CI entirely. Blocking it would break every deploy and
  harden nothing. Throttling makes enumeration expensive, and the disclosure itself stays an
  application concern — `/version` should answer "am I running what you expected" rather than "here
  is what I am running", and `/metrics` should not carry the digest as a label at all. Both are
  reported to the application lane rather than worked around at the edge.

The block rule is **not** gated on `waf_enabled`. Managed rules are a tunable paid product an
environment can reasonably go without; refusing a path that should never have been public is a
configuration line that costs nothing, and the environment running production's exact bytes is the
last place to leave it off.

`/healthz` and `/readyz` stay reachable and unthrottled, which is a choice: the same health gate
polls `/healthz`, and they disclose nothing but liveness.

### The shared zone, which is a real collision

`tf/main.tf` passes the **same `zone_id`** for production and staging, and a `cloudflare_ruleset` of
`kind = "zone"` is the single entrypoint for its phase on that zone. Two states therefore manage one
object per phase: whichever environment applies last owns the rules, and the other keeps a state
entry for rules that are no longer there. Zone settings have the same shape — `ssl`, HSTS and
`tls_client_auth` are zone-wide, so one environment's value is the other's. The fix is a zone per
environment and it is a root change. The one mitigation that is in place:
`authenticated_origin_pull = false` **drops** the resource rather than setting the setting to `off`,
so an environment that opts out cannot disable it for the environment that opted in.

---

## The Kubernetes API, and what hardening covers

`authentication_mode = "API"` — access entries, no `aws-auth` ConfigMap. The ConfigMap has no audit
trail, no IAM policy semantics, and exactly one failure mode: a bad edit locks everyone out of a
live cluster. Kubernetes secrets are envelope-encrypted with a customer-managed key
(`encryption_config.resources = ["secrets"]`), so a secret read out of etcd is useless without a KMS
call that is logged and revocable. `audit` and `authenticator` control-plane logs are on, which is
what makes "who reached it, and what did the authenticator decide" answerable after the fact.

`endpoint_public_access` defaults to **false**, and `public_access_cidrs` to `[]`. Both halves
matter, because an empty CIDR list on its own **fails open**: `publicAccessCidrs` is optional at the
EKS API and an absent value means `0.0.0.0/0`. The two variables therefore validate each other — an
enabled public endpoint with an empty or wider-than-`/16` list is a plan error.

There is deliberately nothing honest to allowlist. The only principal that needs the Kubernetes API
is `terraform apply`, for the two Helm releases in `modules/gitops`; delivery is ArgoCD pulling from
inside the cluster. Terraform runs exclusively on GitHub-hosted runners
([ADR 0009](docs/decisions/0009-github-hosted-runners.md)), which have no stable egress range, and
allowlisting GitHub's published Actions ranges would reduce "the internet" to "anyone who can run a
workflow on GitHub-hosted infrastructure" — a larger number in a field that looks like a boundary.

**The consequence is stated in the module and repeated here because it is load-bearing:** with the
default posture, a from-scratch apply from a GitHub-hosted runner **cannot reach the API and the two
Helm releases fail.** The module fails closed on purpose, so the platform has to choose an access
path rather than inherit `0.0.0.0/0` because bootstrap was easier that way. The preferred path is an
ephemeral in-VPC executor for the Helm stage only; the alternatives and their costs are in
[`tf/modules/cluster/README.md`](tf/modules/cluster/README.md).

### Node hardening covers the smaller half of the cluster

Worth reading before trusting the word "hardened" anywhere near this platform. Auto Mode is the
primary compute, and its nodes launch from launch templates AWS owns and does not expose. So
IMDSv2-required, `http_put_response_hop_limit = 1`, `instance_metadata_tags = disabled`, Bottlerocket
and encrypted gp3 on both volumes are set on the **small tainted platform pool** and on nothing
else. The column with the most controls is the column with the fewest nodes.

The specific unverified exposure, written as a question rather than a reassurance: **the IMDS hop
limit on Auto Mode nodes has not been read off a running cluster.** If AWS launches them with a hop
limit above 1, a compromised container on Auto Mode capacity can reach `169.254.169.254` and obtain
the node role's credentials. That role is AWS-managed and scoped to joining the cluster and pulling
images, which bounds the damage without removing it. The mitigation that works regardless of the
launch template is a NetworkPolicy denying `169.254.169.254/32` from workload namespaces — and there
is no NetworkPolicy anywhere in this repository (see [Gaps](#gaps)).

### The pause switch and the recovery path

An SSM parameter `/<name>/deploys_enabled`, read by the publish job before anything is published,
with `ignore_changes = [value]` on the Terraform resource so that an operator flipping it during an
incident is not quietly flipped back by the next apply. The deploy role may read it and not write
it; the Terraform role is denied every write to it by the boundary; and a successful write fires an
EventBridge rule, because a successful write is either an operator stopping deploys — exactly when
the rest of the team should hear about it — or an identity that should not exist.

Rollback is `scripts/rollback.sh prod "reason"`. It needs `gh` and nothing else: no clone, no
cluster, no AWS credentials, no kubectl, because the recovery path must work from a phone on a
train. It has **no approval gate**, deliberately — a gate on the recovery path is a gate on the
recovery — and what keeps that safe is that it can only return to a digest this environment has
already run successfully. `known-good.json` is written by `deploy.yml`'s `confirm` job *only after*
the health gate passed, which is the entire value of the file: it is not "the last thing we
deployed", it is "the last thing we deployed that then served traffic inside its error budget".
Rolling back to the previous commit would, after two bad deploys, roll back to another bad deploy.

The health gate's threshold is **2%**, and it is the same number in three places by construction: the
canary `AnalysisTemplate`
(`failureCondition: isNaN(result[0]) || result[0] > 0.02`), the `CheckoutErrorRateHigh` alert in
[`gitops/platform/observability/slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml)
(`checkout:error_ratio5m > 0.02`), and the pipeline's gate (`healthgate.sh … 2`). A deploy that
would page somebody should not pass a gate.

---

## The boundary this repository deliberately does not own

Service Control Policies are not managed here, and the platform is **not correct without them**.
Both halves of that sentence are the point, and the full argument is
[ADR 0010](docs/decisions/0010-organization-scps-out-of-scope.md).

The general rule is one sentence: **a boundary may not be managed by the thing it bounds.** An SCP is
a ceiling on every principal in an account, including the one applying this stack — so a stack that
manages its own SCP can raise its own ceiling, and editing the SCP is a shorter path than defeating
the permissions boundary. There is also a mechanical reason that would be sufficient on its own:
SCPs are an Organizations API in the *management* account, and giving this pipeline a role there to
configure the limits on itself is the single most consequential credential in an AWS estate.

The same sentence explains two other residual risks in this design: the ArgoCD AppProject is synced
by the root Application it constrains, and the CloudTrail evidence bucket lives in a stack the
pipeline cannot apply (which is the version of the rule that *was* actually implemented).

What must exist at the OU level regardless — deny leaving the Organization, deny
disabling CloudTrail/GuardDuty/Config, deny the state and evidence bucket destructive actions
account-wide, deny `iam:CreateUser`/`CreateAccessKey`/`DeleteRolePermissionsBoundary` account-wide,
require a permissions boundary on every `iam:CreateRole`, restrict to approved regions — is
tabulated in the ADR with, for each row, why the account-level control here is not a substitute. The
short version: the denies in this repository bind the roles *this stack creates*. An SCP binds every
principal, including a role created five minutes ago by a compromised pipeline, and including the
account's own administrator.

And the honest answer to "then how do you know the SCPs are there": we do not, from here, and
nothing in this code checks it. A `check` block cannot assert it — a principal cannot read the
policies that constrain it without Organizations read access. The detection layer is the
compensating control.

---

## Gaps

What is **not** secured. Each with the real risk and what would ship next. This is the section to
read if you are reading only one.

### 1. The ALB is internet-facing and directly reachable — the largest exposure in the design

`alb.ingress.kubernetes.io/scheme: internet-facing` in
[`gitops/apps/checkout/base/ingress.yaml`](gitops/apps/checkout/base/ingress.yaml). `ssl = "strict"`
protects Cloudflare → origin; **nothing protects origin → world.** An attacker who reaches the ALB
directly is past the WAF, past the rate limit, and past HSTS.

Finding it is one lookup. The edge publishes a predictable convention — `origin-api.<zone>`, built
by prefixing the public hostname's first label — and both overlays commit an Ingress rule for it. The
record is in public DNS and the certificate the ALB serves for it is in certificate-transparency
logs. `var.origin_label` makes the convention an input rather than a literal, and the variable's own
description is clear that this is **not** the control: changing it raises the cost of the first guess
and nothing after it, and it is not free, because the Ingress host rules and the ACM certificate must
match.

**It is now also load-bearing for tenant isolation, which makes it worse than it was.**
`POST /api/checkout` binds a request to a merchant using `r.Host`
([`app/main.go`](app/main.go)): a hostname in `TENANT_HOSTS` is that merchant's and nobody else's, a
hostname in `SHARED_HOSTS` serves all of them, anything else is a 403 before the body is read, and a
body claiming a different merchant than its Host is a 403 too. Cloudflare and the ALB pass `Host`
through — so **an attacker reaching the origin directly chooses their own `Host`**, and therefore
their own merchant binding. The handler's comment says this in the code: the binding stops one
merchant, or a bug in one merchant's integration, from acting for another *through the edge*. It is
not authentication, and calling it that would be the dangerous part.

**What exists in `tf/modules/edge/`, precisely — two controls, and they are not alternatives:**

| | Wired? | What it is worth today |
| --- | --- | --- |
| **Authenticated Origin Pull** (`cloudflare_zone_setting.authenticated_origin_pulls`, `tls_client_auth`) | **yes** — `var.authenticated_origin_pull` defaults to `true` and the root passes nothing, so it is on | **nothing yet.** It is inert until the origin *verifies* the certificate, which needs mutual authentication on the ALB against Cloudflare's CA — an ingress annotation, therefore a GitOps change this module cannot make. And the zone-level form uses Cloudflare's **shared** certificate, so even once verified it proves "arrived via Cloudflare", not "arrived via our account". The per-zone form needs a certificate and key that do not exist. |
| **Cloudflare-IP-only ingress** (`data.cloudflare_ip_ranges`, surfaced as the `origin_lock` output) | **no** | The ranges are read from Cloudflare's API — not a list written from memory, which would be wrong the day Cloudflare adds a range — and the `origin_lock` output carries them for whatever enforces them. **Nothing consumes that output.** There are no root outputs by design, and no `inbound-cidrs` annotation or security group anywhere: `grep -rn inbound-cidrs` finds only prose. |

So the origin lock is, today, **one control out of two, and the one that is on is a prerequisite
rather than a control.** The module's README says exactly that, and the `origin_lock` output's own
description is written as "the other half's input".

**What would ship next**, in preference order: a security group Terraform owns, named in
`alb.ingress.kubernetes.io/security-groups`, whose rules Terraform refreshes from `origin_lock` on
every apply — better than committing `inbound-cidrs` to the overlay, which is a snapshot that
silently ages. Note that naming a security group makes the load-balancer controller stop managing
one, so backend rules to the node security group have to be requested explicitly with
`manage-backend-security-group-rules`. The stronger answer is a Cloudflare Tunnel, so the origin has
no public listener at all. And independently, the edge should inject the merchant as a header derived
from the custom hostname (a transform rule or Worker), because a header survives both possible
answers to the unresolved question of what `Host` merchant traffic actually arrives with — which
`base/ingress.yaml` documents as never having been verified against Cloudflare.

One partial mitigation that does exist, and is worth no more than it is worth: the tenancy ConfigMap
lists only the two hostnames each environment's Ingress asserts, so `POST /api/checkout` sent to the
ALB's own DNS name gets a 403 because that name is in neither list. It does nothing for the other
routes and it is not a substitute for restricting the ALB.

### 2. One cluster-wide External Secrets identity

External Secrets Operator runs once per cluster with **one** IRSA role,
`zenith-<env>-secrets-operator`, and that role can read **every** platform secret — including
`zenith-<env>/cloudflare`, the API token that manages the edge. So the reachable prize from the
`checkout` namespace is the control sitting in front of the ALB: a token with zone-edit rights on
the zone that is the WAF, the rate limit and the TLS posture for both environments.

The Gatekeeper constraint
[`policy/constraints/checkout-secret-paths.yaml`](policy/constraints/checkout-secret-paths.yaml) is
what stands in the way, and it is a **compensating control at admission, not isolation**. It refuses
an `ExternalSecret` in `checkout` that names a key outside `zenith-{prod,staging}/checkout`, refuses
`dataFrom.find` (which selects by pattern and so cannot be checked against a path list), and refuses
a `ClusterSecretStore` reference. The underlying grant is unchanged: the controller's role still
reads everything, and anything that can get an `ExternalSecret` admitted — or that can reach the
controller's own service account token — gets whatever it asks for.

**The real fix is specified and unbuilt:** a role per namespace, trusted from that namespace's own
service account, with `GetSecretValue` on only that namespace's secrets. The pieces are already
shaped for it — `modules/secrets` takes an `operator_service_account` object, the AppProject
structure anticipates a project and namespace per merchant tier — and what is missing is the
per-namespace role and an ESO deployment model that uses it. Until then the constraint is the
control and it is one layer, in a webhook, on a cluster where the add-on project is also forbidden
`ExternalSecret`, `SecretStore` and `PushSecret` precisely because of this.

### 3. The ruleset bypass actor

`main` requires a reviewed pull request, code-owner review and seven status checks. The pipeline
commits an image digest to `gitops/apps/checkout/overlays/<env>/` and does not open a pull request,
so the GitHub Actions app is a **bypass actor** on that ruleset
([`.github/rulesets/main.json`](.github/rulesets/main.json) carries one entry with
`actor_id: "PLACEHOLDER"`, left as a string on purpose so applying the ruleset fails with a type
error rather than silently installing a bypass for an id nobody checked). Without it, every deploy
and every rollback fails with a 409 — that is not a theoretical gap, it is the whole pipeline and the
recovery path with it.

**A bypass is all-or-nothing and cannot be path-scoped.** GitHub has no way to express "this actor
may write only under `gitops/apps/**/overlays/**"`. So, concretely: **any workflow in this repository
granted `contents: write` can push arbitrary content to `main`, bypassing review, code owners,
required checks and `required_signatures` — and `main` is what ArgoCD reconciles with
`selfHeal: true`.** Three jobs hold that grant today (`promote` and `confirm` in `deploy.yml`,
`revert` in `rollback.yml`) and adding a fourth is a one-line diff.

The compensations are **detective only**, and `.github/rulesets/README.md` tabulates what each one
misses:

- `assert_writable_path` in [`scripts/lib.sh`](scripts/lib.sh) anchors the allowed paths to
  `^gitops/apps/[a-z0-9-]+/overlays/(staging|prod)/(kustomization\.yaml|known-good\.json)$`, with
  the components constrained rather than globbed so no argument can walk out with `..` and have the
  Contents API normalise it. The file's own comment says it is **not a security boundary**: a
  workflow with `contents: write` does not have to call these scripts.
- [`.github/workflows/main-push-policy.yml`](.github/workflows/main-push-policy.yml) fails any push
  to `main` whose **committer** is the Actions app and whose diff leaves those paths, and any commit
  committed by neither GitHub nor the pipeline. It runs *after* the push, and ArgoCD may have synced
  already.
- `commit-signatures.yml` also runs on `push: main`, so a commit that bypassed the platform's
  signature rule is still checked — after the fact.

Both detective checks are keyed on the **committer**, not the author, for the reason in
§[Signatures](#signatures-and-what-each-one-actually-proves). Neither is in `required_status_checks`,
and the README explains why that is correct rather than an omission: they run on `push` only, so a
required context that can never report is not a gate, it is a permanent merge block.

The rejected alternatives are worth reading in `.github/rulesets/README.md` — a deploy key (rejected
because commits made over Git are signed by whoever holds the key, not by GitHub, which breaks the
`signatureKeys` check and would mean a private key on a runner); a dedicated GitHub App (genuinely
better, rejected because its private key is a repository secret readable by any job that declares
the environment holding it, buying a narrowing at the cost of the one long-lived credential this
platform does not have); pointing ArgoCD at an unprotected branch (relocates the hole and makes it
bigger, since such a branch is writable by *every* account with write access); and auto-merge, which
cannot work because GitHub does not let the Actions app approve a pull request.

**The preventive answer is a separate GitOps repository**, where the pipeline's write access is to a
repository containing no workflows, no Terraform and no application code. The path allow-list and
`main-push-policy.yml` both become redundant rather than load-bearing, which is the sign that it is
the right shape. It is not done here because it is a second repository, a second ruleset, a change
to `repoURL`, a second `sourceRepos` entry and credentials for ArgoCD to read it.

### 4. CODEOWNERS names teams that do not exist

Every owner in [`.github/CODEOWNERS`](.github/CODEOWNERS) is a `@zenith-ai/*` team in a placeholder
organisation. **GitHub silently ignores a CODEOWNERS entry naming an owner it cannot resolve** — no
warning, no annotation, the line stays and review of that path keeps *looking* required. So the
review requirement on `/tf/modules/cicd-identity/` (the OIDC trust policies and the deny boundary),
on `/.github/` (where a workflow file can mint cloud credentials) and on `/policy/` currently
resolves to **nobody**, and `require_code_owner_review` in the ruleset cannot help: it enforces the
file, not whether the file is true.

This is a prerequisite, not a parallel item. **The bypass in §3 is only defensible once this is
fixed**, because CODEOWNERS on `/.github/` and `/scripts/` is the control that is supposed to catch
the diff adding a fourth job with `contents: write`.

There is a CI check: the `codeowners` job in `validate.yml` runs
[`scripts/check-codeowners.sh`](scripts/check-codeowners.sh), which resolves every owner against the
API and fails when one cannot be confirmed — which today is all four. It is deliberately **not** a
required status check, because a required check that fails for a known reason on every pull request
blocks all work and teaches people to route around checks. Promoting it is the last step of creating
the teams, and the one-line diff is written out in `.github/rulesets/README.md`. Note also that
`GITHUB_TOKEN` cannot list teams and answers with the same 404 as a missing team, so the script says
which of the two it is looking at rather than guessing; a `CODEOWNERS_TOKEN` with `read:org`
upgrades "unconfirmed" to definitive. It is the only repository secret this pipeline references.

### 5. Staging's deliberate weaknesses are a security concern, not just a cost one

Staging runs **production's identical image digest** — that is the platform's central promise, and it
is also why its weaknesses matter. A byte-for-byte replica of a checkout API with a weaker edge in
front of it is a good place to develop an exploit before firing it at the real one. And staging is
where unreviewed code lands first, so the environment most likely to contain an exploitable bug is
the one with less in front of it.

Consistent with README's "Staging's deliberate weaknesses" section, and classified by whether the
divergence is defensible:

| Divergence | Verdict |
| --- | --- |
| **No Cloudflare WAF managed rules** (`waf_enabled = local.env == "prod"`) | the one that is genuinely a security concern. Mitigations that do apply: no production data, a separate AWS account, the same admission policies, the same IAM-only cluster authentication, the same rate limit, the same `/metrics` block. Note the zone is *shared* with production, so the ruleset is already paid for — the argument for leaving it off is thinner than it looks |
| **No VPC flow logs** (`flow_logs = local.env == "prod"`) | also not defensible, and **not currently in README's list.** It removes the only record of what talked to what in the environment most likely to be compromised first |
| One NAT gateway; no ECR VPC endpoints; smaller nodes, fewer replicas; shorter secret recovery window | legitimate — availability and cost trades in an environment whose job is to be rebuilt |
| ~~No rate limit~~ | **fixed.** `var.rate_limit` can no longer be null and both environments get 300/60s |
| GuardDuty: `volume_malware` and `node_runtime` off in staging | deliberate and costed: a compromise of staging is meant to be found by the same findings that would appear in production, a few hours later |

### 6. No NetworkPolicy anywhere

`grep -rni networkpolicy` finds three comments and no manifest. The consequences:

- **`/metrics` on 9090 is off the internet but reachable from any pod in the cluster.** The separate
  listener is enforced by the ALB target group (the Ingress backend names the `http` port) rather
  than by remembering to keep a path out of a rules list, which is the right mechanism — but it
  narrows the exposure to the cluster rather than closing it. The `Rollout` says so inline.
- There is no east-west segmentation at all: any pod can reach the checkout service's 8080, the
  observability stack, and External Secrets' webhook.
- The IMDS mitigation in §[Node hardening](#node-hardening-covers-the-smaller-half-of-the-cluster)
  depends on a NetworkPolicy that does not exist.

What would ship next: default-deny ingress in `checkout`, allowing the ALB target group and the
`observability` namespace's scraper only; and an egress rule denying `169.254.169.254/32` from
workload namespaces. Both are GitOps changes. The tenant AppProject does not currently permit
`networking.k8s.io/NetworkPolicy`, so the whitelist in `charts/platform/values.yaml` needs one more
kind in the same commit.

### 7. The Cloudflare token's delivery is documented and not built

Covered above: `CLOUDFLARE_API_TOKEN` is referenced only in a comment, no workflow step fetches it
from Secrets Manager, and the `cloudflare` secret container holds no value. Risk: an apply fails at
the provider; and the design intent — that the token exists in one account where reading it is an
IAM decision with a CloudTrail entry, rather than as a GitHub secret — is not yet realised anywhere.
What would ship next is a step in `terraform-session` that reads the secret and exports the variable,
which the exec role can already do through `PowerUserAccess`.

### 8. Signature enforcement is in a state that refuses to plan

`tf/modules/gitops` has `require_signed_revisions` defaulting to **true** and `gpg_public_keys`
defaulting to **`{}`**, and `tf/main.tf`'s `module "gitops"` passes neither. The validation on
`gpg_public_keys` — `!var.require_signed_revisions || length(var.gpg_public_keys) > 0` — is therefore
false, and `terraform plan` fails on it.

That is fail-closed in the right direction, and the reason is excellent: an AppProject requiring a
key the server does not have refuses to sync **every** Application in the project, *including the
root Application that manages the project*, so the repair cannot arrive by pull request — and the
obvious field resolution, deleting `signatureKeys` from the live object, removes the boundary
permanently and leaves no diff. The module's variable description is explicit that failing a plan is
cheap and that is not.

But the repository as committed is in neither of the states
[`tf/modules/gitops/README.md`](tf/modules/gitops/README.md) documents: step 1 wants
`require_signed_revisions = false` **and** `projects.signatureKeys` empty in
`charts/platform/values.yaml`, and the values file ships a key id. So the first apply needs a
deliberate call-site decision. What ships next is the three-step bootstrap in that README: apply with
the boundary off, load the armoured public key by apply, then turn the requirement on by pull request
— where the pull request that does it must itself be signed by that key, or the first thing
enforcement rejects is the commit that introduced it.

Also: the key id `4AEE18F83AFDEB23` is GitHub's well-known web-flow key id, but it was **not**
verified against `https://github.com/web-flow.gpg` from here, and `tf/modules/gitops/README.md`
marks it `PLACEHOLDER` for that reason while `charts/platform/values.yaml` presents it without the
caveat.

### 9. Smaller gaps, each real

- **No two-party control on break-glass.** The role is built in
  [`tf/s3_state/break_glass.tf`](tf/s3_state/break_glass.tf) with fresh MFA
  (`aws:MultiFactorAuthPresent` plus `MultiFactorAuthAge < 3600`), a one-hour session ceiling,
  `AdministratorAccess`, no permissions boundary (it is the identity that repairs the boundary), and
  an alarm on `AssumeRole` against it. IAM has no concept of two-party control — a trust policy
  evaluates one principal's request — so the honest state is single-party break-glass with MFA whose
  use is alarmed. Worse: **there is no human principal in this account at all** today, so the only
  identity that can assume it is the account root user. The role exists as a named, stable ARN
  precisely so an IdP group can be pointed at it later without the pipeline being involved.
- **The state bucket's principal fence is empty.** `allowed_principal_arns = []` in `tf/s3_state`,
  so the bucket policy has no principal fence yet; it is populated on a second apply once the exec
  role and the break-glass role both exist. Setting it earlier locks the bucket against the pipeline
  that needs it.
- **No state archive outside the account.** Object Lock, versioning and the deny boundary protect
  state *within* the account. Nothing survives the account itself. A compromised production account
  can rewrite the record of what production is.
- **The log bucket's retention is still the pipeline's to change.** The append-only deny stops
  deleting the bucket and its objects; it does not stop rewriting the lifecycle rule to expire the
  logs tomorrow. That change is itself a management event in the trail. Closing it properly means
  moving the bucket into the bootstrap stack, which costs managing retention from the platform
  stack.
- **The rulesets have never been applied.** Both files are JSON in the repository, created by a
  human with admin through the API — deliberately not by a pipeline that would then be able to
  rewrite its own constraints. Until they are applied and confirmed with
  `gh api .../rulesets/rule-suites`, every protection in §3 and §4 is a file rather than a rule.
- **One `PLACEHOLDER` human login** in `.github/allowed-signers`, and placeholder account ids,
  Cloudflare zone and account ids, and GitHub org/repo throughout. These are security-relevant
  rather than cosmetic: they appear in OIDC trust policies and in the Ratify certificate identity.
- **P95 is measured at the service, not the ingress**, so the SLO misses ALB queueing and TLS
  termination. Mentioned here only because an SLO that measures the wrong hop is a detection gap.
- **ECR enhanced scanning** is on (`scan_on_push = true`, immutable tags), but nothing gates on its
  findings — the gate is Trivy at build time and `trivy-operator` at runtime.

---

## Unverified claims

No AWS account and no cluster has ever existed for this repository, so nothing below has been
observed against one. (The pipeline itself has run, and the scanners and unit tests with it — see
the register; what follows is the subset that an account or a cluster would be needed to confirm.)
The following claims in this document therefore rest on reading code and provider schemas rather
than on observed behaviour, and each should be checked on the first real run:

1. **Every IAM policy's effective behaviour.** No `terraform plan` has run, so no trust policy, deny
   statement or boundary condition has been evaluated by AWS. Specifically unverified: that the
   boundary document fits inside the 6,144-character managed-policy limit; that
   `iam:PermissionsBoundary` comparisons behave as intended against the upstream EKS module's roles;
   and that `PowerUserAccess` plus the inline IAM grant is actually sufficient for a full apply.
2. **The OIDC claim values.** `sub`, `job_workflow_ref` and `runner_environment` are documented
   GitHub behaviour, but no token has been inspected. The `cosign verify` and Ratify
   `certificateIdentity` strings assume `job_workflow_ref` for `deploy.yml` called by `ci.yml` is
   `deploy.yml` at the *caller's* ref.
3. **`data.cloudflare_ip_ranges`' attribute names** (`ipv4_cidrs`, `ipv6_cidrs`) match Cloudflare's
   `/ips` API and the v4 provider, but could not be checked against the v5 provider schema.
4. **The Cloudflare managed ruleset id** is Cloudflare-documented; the OWASP CRS id is not pinned
   because it could not be verified.
5. **Which `Host` merchant custom-hostname traffic arrives with.** `base/ingress.yaml` asserts
   `origin-api.<zone>` and says the assertion has never been verified against Cloudflare. The tenant
   binding is latent either way — see §1 of the gaps.
6. **The IMDS hop limit on Auto Mode nodes**, which decides whether a compromised container can
   reach the node role's credentials.
7. **Every scanner's output.** Trivy, CodeQL, ZAP, `golangci-lint` and `trivy-operator` have never
   run here, so the linter set, `.zap/rules.tsv` (which contains no suppressions — `grep -cv '^#'`
   returns 0) and the expectation that HIGH/CRITICAL is survivable with
   `exclude-downloaded-modules: false` are all unverified against a real run.
8. **The Ratify chart version** `1.4.9` is inferred from the project's latest GitHub release; the
   chart is OCI-only and anonymous tag listing was refused.
9. **Gatekeeper and PSA behaviour.** No manifest has been admitted or rejected by a running cluster.
   The constraint templates' Rego has been parsed as YAML, not executed.
10. **GitHub's silent handling of unknown CODEOWNERS teams** is documented behaviour and the reason
    `check-codeowners.sh` exists; it has not been observed in this repository.

---

## Reporting a vulnerability

This is a public assessment repository. There is no security team, no triage rotation and no
response-time commitment, and inventing one here would be the same kind of overclaim this document
spends its length avoiding.

If you find something: open a GitHub issue, or if you would rather not do that in public, use
GitHub's private vulnerability reporting on this repository. Please include the file and line, since
every claim in this document is meant to be checkable that way.

Two things worth knowing before you look. Nothing here is deployed — there is no running system to
test against, and the account ids, hostnames, zone ids and GitHub org are placeholders. And the
[Gaps](#gaps) section above is deliberately exhaustive: if you find something in it, you have found
something we also found, which is useful confirmation but not news. The valuable report is the one
that is not in it.
