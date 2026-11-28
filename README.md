# Zenith AI — multi-tenant checkout platform

Platform slice for a commerce backend that runs checkout, subscriptions and analytics for many
merchants on one shared cluster, each merchant on its own custom domain. AWS (EKS Auto Mode) behind
Cloudflare, delivered by GitHub Actions and ArgoCD, with Terraform as the only thing that touches
AWS.

Two environments, **staging** and **production**, in separate AWS accounts, from **one** Terraform
stack — so staging mirrors production by construction rather than by review discipline.

> **Status.** Every part of the brief has its deliverable: the Terraform layer, the ArgoCD platform
> chart, the pipeline, the GitOps manifests, the demo service, and all five documents. What remains
> is recorded as a gap in a named control rather than a missing file — including four gates that are
> **deliberately red**, each a prerequisite with an owner rather than a bug.
>
> Almost nothing here has been executed, and the exceptions are listed rather than implied: the
> [Mock & Non-Execution Register](#mock--non-execution-register) names every command that was run,
> every one that was not, and the two defects that running things found anyway.

## Layout

| Path | What lives there |
| --- | --- |
| `tf/` | the single root stack — wiring only, zero resources |
| `tf/envs/{main,stag}/main.hcl` | per-environment backend configuration (not root modules — see `tf/envs/README.md`) |
| `tf/modules/` | ten modules, each owning resources behind a narrow typed interface |
| `tf/s3_state/` | one-time bootstrap of an account's state bucket — a root, not a module, because it exists to break a cycle; the only Terraform a human runs |
| `charts/platform/` | the single ArgoCD chart: **three** AppProjects (root, add-ons, tenants) + root Application + add-ons + ApplicationSet |
| `gitops/platform/` | what ArgoCD deploys that is ours rather than upstream: namespaces and their Pod Security labels, the Ratify trust policy, the SLO rules |
| `gitops/apps/checkout/` | the workload. `base/` is identical everywhere; `overlays/{staging,prod}/` holds the digest the pipeline writes, the hostnames and the replica count |
| `policy/` | Gatekeeper constraint templates and constraints — digest-only images, allowed registries, signatures, resources, ownership labels |
| `docs/decisions/` | ten decision records for the choices worth challenging |
| `app/` | the checkout service: `/healthz`, `/readyz`, `/version`, `/metrics`, `/api/checkout`. Standard library only, digest-pinned Dockerfile |
| `.github/workflows/` | `ci.yml` (main and tags only), `deploy.yml` (per-environment, called twice), `terraform.yml` (plan on pull requests, apply on merge), `validate.yml` (every check, on pull requests and main), `commit-signatures.yml`, `main-push-policy.yml`, `rollback.yml` |
| `.github/actions/` | the shared pieces: `build-image` (build + scan), `ecr-session` (OIDC + crane + registry login) and `terraform-session` (a composite action, not a reusable workflow — a reusable workflow would change `job_workflow_ref` and need its own IAM trust entry) |
| `.github/rulesets/` | the repository's own protections as JSON, with the reasoning — and the one gap GitHub cannot express — in `.github/rulesets/README.md` |
| `.github/CODEOWNERS` | who has to approve what. Only load-bearing because the ruleset requires it |
| `scripts/` | the pipeline's logic, out of YAML: `healthgate.sh`, `gitops-set-image.sh`, `gitops-commit-file.sh`, `app-fqdn.sh`, `rollback.sh`, plus the gates no scanner provides — `check-yaml.py` (duplicate keys), `check-manifests.py` (the ArgoCD and workload assertions), `check-codeowners.sh` |
| `docs/part1-terraform-bugs.md` | Part 1: the eight defects, what each caused, and the fix |
| `docs/part3-pipeline-debug.md` | Part 3: two root causes, one derivative failure, and the corrected workflow |
| `SECURITY.md` | the threat-driven write-up: what is enforced, what each signature check actually proves, and an exhaustive gaps section |
| `COST_NOTES.md` | Karpenter vs Cluster Autoscaler vs Auto Mode, Cloudflare vs CloudFront, the autoscaling and caching posture, the budget brake — pricing models, deliberately no invented totals |
| `ON-CALL.md` | first fifteen minutes, rollback, the break-glass path whose obvious version does not work here, backups, DR, and a postmortem template |
| `dashboards.md` | the two SLOs, the burn-rate alerting, the panels with their queries, and what is not observable here |
| `docs/technical-questions.md` | the six optional questions — all six answered, each grounded in the paths it touches |
| `flake.nix`, `nix/` | a development shell holding no version numbers: `nix/versions.nix` reads them out of the files CI itself reads, so the shell cannot drift from the gate. See `docs/nix.md` |
| `docs/supply-chain-pins.md` | every third-party pin, how it was resolved, and the exceptions |

## Key Decisions

Ten of them, in full, with alternatives and accepted costs, in
[`docs/decisions/`](docs/decisions/README.md). The four that shape everything else:

### 1. One stack; the environment is derived from credentials, never passed

Backend configuration accepts no interpolation and cannot be read back by the configuration, so a
root module cannot be parameterised by environment. Rather than duplicate the stack per environment,
there is one stack, re-initialised against a different backend file — and the environment is
*derived* by looking the authenticated account up in a map:

```hcl
accounts = { "200000000002" = "main", "843079023036" = "stag" }
env      = local.accounts[data.aws_caller_identity.current.account_id]
```

A variable, a workspace name or a marker file are all assertions *about* the environment that can be
wrong. The account you authenticated to **is** the environment. Two interlocks bind state location
to that identity: per-environment state roles scoped to their own key prefix in IAM, and a
`terraform_data` tripwire so state written as one environment cannot be planned as another.

**Cost:** one state per environment holds network, cluster, registry and edge together, so apply
permissions cannot be scoped per layer and a Cloudflare tweak plans everything. And because identity
is an STS call, there are no offline plan artifacts. [→ 0001](docs/decisions/0001-one-stack-env-from-credentials.md)

### 2. Separate accounts for staging and production, not an isolated VPC

The brief offers either. Accounts give a hard blast-radius boundary, separate quotas and separate
credentials; an isolated VPC in one account shares an IAM boundary, a service-quota pool and a
CloudTrail, so a mistake with a wildcard resource reaches both.

Each account also holds **its own** Terraform state, following AWS Prescriptive Guidance rather than
HashiCorp's central-admin-account pattern. That removes a trust hub instead of creating one, and
makes the state↔account binding inherent: staging credentials cannot reach production's bucket
because it is in another account, so there is no trust policy or prefix condition to maintain
correctly. The backend files lose `assume_role` entirely.

**Cost:** a second account to bootstrap and bill, a bootstrap that runs twice, and no single place to
audit state access. More importantly, an account's blast radius now includes its own state — a
compromised production account can rewrite the record of what production is. Object Lock, versioning
and a deny boundary covering `s3:DeleteObjectVersion` and every bucket-configuration action on
`*-tfstate-*` are implemented against that; an archive outside the account is not, and is listed in
the register. [→ 0004](docs/decisions/0004-state-in-each-account.md)

### 3. EKS Auto Mode instead of a Karpenter installation

Auto Mode *is* AWS-operated Karpenter — the same NodePool API, with the controller, node AMIs, node
IAM role, instance profile and interruption queue operated by AWS. The brief's Karpenter and
AWS-Load-Balancer-Controller items are met by their managed equivalents, stated plainly rather than
left for a reviewer to notice. A small tainted managed node group remains for ArgoCD and the
admission path, which must not depend on capacity that only appears once admission succeeds.

**Cost:** a mixed cluster re-requires the `vpc-cni`, `kube-proxy` and CoreDNS add-ons that
Auto-Mode-only clusters do without, plus a per-instance management fee on Auto capacity. The unwind
path back to self-managed Karpenter is kept cheap on purpose.
[→ 0002](docs/decisions/0002-auto-mode-over-karpenter.md)

### 4. A registry per account; no shared ECR

The usual argument for sharing is "the bytes tested in staging are the bytes in production" — but an
image digest is a hash of the manifest, so pushing the same build to two registries yields the same
digest in both. The guarantee comes from content addressing, not from a shared registry. What
sharing *does* add is a standing trust relationship from the environment where unreviewed code lands
first into the one that takes payments.

**Cost:** the image uploads twice, and a promotion must verify the digest in the target registry
rather than assume it. [→ 0005](docs/decisions/0005-registry-per-account.md)

### 5. A boundary is never managed by the thing it bounds

This started as three separate arguments and turned out to be one sentence, which is why it is here
rather than buried in an ADR.

The pipeline is the most privileged identity in each account — Terraform runs only in CI, so there
is no human credential to compete with it. That makes every control it could edit advisory. The
consequence is applied in four places, and the cost is paid in four places too:

- **A managed permissions boundary** carried by every role the stack creates, with `iam:CreateRole`
  conditioned on carrying it and `sts:AssumeRole` denied outright. Without it, the deny boundary
  protected one role while that same role could create a second one, attach `AdministratorAccess`
  and assume it — three API calls past every deny. The cost: three modules had to accept the
  boundary as a *required* input, because an optional one turns a plan-time missing argument into an
  `AccessDenied` half-way through an apply.
- **The CloudTrail evidence bucket lives in the bootstrap stack**, which this pipeline cannot apply,
  and its bucket policy fences the platform principals out from both directions. A trail the
  escalated role can erase is not evidence. The cost: a human applies that stack, and the bucket
  name is composed from a prefix rather than read from an output, because it is in another state.
- **Service Control Policies are deliberately not here at all**
  ([0010](docs/decisions/0010-organization-scps-out-of-scope.md)). An SCP is a ceiling on every
  principal in the account including the one applying this stack, so a stack that writes its own SCP
  can raise its own ceiling. The cost is the uncomfortable one: the platform is **correct for the
  layer it owns and depends on a layer it does not**, and nothing in this code can check that layer
  is there.
- **The ArgoCD trust boundary is the known exception.** The root Application syncs the chart that
  defines all three AppProjects, so the boundary is managed by the thing it constrains, and
  Terraform's `ignore_changes` means nothing outside Git re-reads it. The only control left is
  CODEOWNERS on `charts/platform/**` — which is why the CODEOWNERS teams not existing is a
  load-bearing gap and not a cosmetic one.

The honest counterargument, which a reviewer should press: every one of these trades a control the
pipeline can fix for a control a human must. That is slower during an incident, and the break-glass
path exists because of it.

### Also decided, and worth a look

`default_tags` through an aliased identity provider to break a provider↔data cycle — **verified: the
plan builds a graph and reports 149 resources to add, with no `Cycle:` error**
([0003](docs/decisions/0003-default-tags-via-alias.md)) · root orchestrates while
modules own resources and hide which upstream module they wrap
([0006](docs/decisions/0006-interface-wrapper-modules.md)) · exactly two Helm releases, then ArgoCD
owns the cluster ([0007](docs/decisions/0007-two-helm-releases-then-gitops.md)) · Terraform runs only
in CI, because no human holds a credential that can change production
([0008](docs/decisions/0008-terraform-runs-only-in-ci.md)) · GitHub-hosted runners only, because CI
is the part of a platform most likely to be compromised and therefore the last place to put a
machine inside the VPC ([0009](docs/decisions/0009-github-hosted-runners.md)) · the workload ships as
a kustomize overlay while every add-on is a chart, which is **interim** rather than designed — it
fell out of how the pipeline writes a digest, and the target is one chart for everything the platform
deploys ([0011](docs/decisions/0011-workload-kustomize-is-interim.md)).

### Staging's deliberate weaknesses

Required by the brief, with the risk owned rather than hidden:

- **No Cloudflare WAF in staging.** Its origin is then protected only by TLS, the ingress and IAM —
  and staging is exactly where unreviewed code lands first, so the environment most likely to
  contain an exploitable bug is the one without managed rules in front of it. Mitigations that do
  apply: no production data, a separate account, the same admission policies, and the same
  IAM-only cluster authentication. [`SECURITY.md`](SECURITY.md) carries the full analysis.
- **One NAT gateway** for the whole VPC, where production runs one per zone. It saves roughly 90 USD
  a month and makes every private subnet depend on one zone staying healthy — a correlated failure
  that arrives during the zone event you are already handling. Acceptable in an environment whose
  job is to be rebuilt; not in the one that takes payments.
- **Not on this list any more: the rate limit.** Staging used to pass `null`, which meant the
  environment running production's identical bytes ran them with the throttle removed — an
  unthrottled byte-for-byte replica of a checkout API being the best place there is to develop an
  exploit before firing it at the real one. The variable can no longer express "no rate limit": a
  permissive environment is a large number a reviewer can see, and an absent one is unrepresentable.
- **No VPC endpoints for ECR.** Image pulls cross the single NAT gateway instead, because in staging
  the endpoints would cost more than the traffic they save. It does mean a NAT-zone failure stops
  new pods pulling images, which is the same correlated risk again.
- **Smaller nodes, fewer replicas**: `t3.large` burstable rather than `m6i.large` on demand, one node
  rather than three, single-replica ArgoCD. Staging's controllers idle most of the day, which is
  what burstable instances are priced for.

## Using it

### Prerequisites

- Terraform **exactly 1.11.4** (`.terraform-version`; `tfenv install` reads it).
- `AWS_REGION` set, and credentials for the account you intend to touch. **Nothing selects the
  environment on the command line** — the credentials do, and the stack derives the rest.
- For the platform stack, those credentials are the environment's Terraform exec role, which only
  GitHub Actions can assume ([0008](docs/decisions/0008-terraform-runs-only-in-ci.md)). Locally you
  can `init` and `validate`; a real `plan` needs that role.

### Bootstrap an account — once per account, by a human

An account's state bucket has to exist before CI can store state in it. This is the only Terraform a
human runs.

```bash
cd tf/s3_state
export AWS_REGION=eu-central-1

terraform init
terraform plan -out=bootstrap.tfplan
terraform apply bootstrap.tfplan
terraform output -raw backend_config      # paste into tf/envs/<env>/main.hcl
```

Run it again with the other account's credentials. Nothing in that stack says which environment it
is: the bucket name is derived from the account id and region. Keep a separate working copy per
account, or move `bootstrap.tfstate` aside between runs, because each run has its own local state.

Two follow-ups, in this order:

1. Move the bootstrap's own state into the bucket it just created — `tf/s3_state/README.md`. This is
   the only legitimate `-migrate-state` in the repository.
2. After the first platform apply has created the exec role, set `allowed_principal_arns` in
   `tf/s3_state/main.tf` to that role plus a break-glass role, and apply again. Setting it earlier
   locks the bucket against the pipeline that needs it.

### Plan and apply the platform

```bash
# production
terraform -chdir=tf init -reconfigure -lockfile=readonly -backend-config=envs/main/main.hcl
terraform -chdir=tf plan  -out=prod.tfplan
terraform -chdir=tf apply prod.tfplan

# staging — same code, different backend file and different credentials
terraform -chdir=tf init -reconfigure -lockfile=readonly -backend-config=envs/stag/main.hcl
terraform -chdir=tf plan  -out=stag.tfplan
terraform -chdir=tf apply stag.tfplan
```

**`-reconfigure` is mandatory; `-migrate-state` and `-force-copy` are forbidden.** `.terraform/`
caches the last backend, so switching environments without `-reconfigure` plans against the wrong
state — and the other two would *copy* one environment's state onto the other's key. Neither flag
appears anywhere in this repository, and CI runs from a clean checkout.

**A first apply into an empty account is two-phase.** The Helm provider's host and CA come from the
cluster module's outputs, which are unknown before the cluster exists:

```bash
terraform -chdir=tf apply -target=module.cluster   # phase 1: control plane and nodes
terraform -chdir=tf apply                          # phase 2: everything, including the two releases
```

That is the honest cost of a single stack, and the signal for when to split cluster from add-ons.

### Add an environment

Say the new one is `dev`, in account `400000000004`.

1. **Create the account** and a GitHub Environment named `dev` with whatever approval rules it should
   carry. The name matters: the OIDC trust policy pins `sub` to
   `repo:<org>/<repo>:environment:dev`, so a job that does not declare `environment: dev` cannot
   assume the role ([0008](docs/decisions/0008-terraform-runs-only-in-ci.md)).

2. **Bootstrap its state**, as above, with that account's credentials.

3. **Create `tf/envs/dev/main.hcl`** from the `backend_config` output. Four lines of location, no
   `assume_role` — the bucket is in the account whose credentials you already hold.

4. **Declare the account** in `tf/main.tf`:

   ```hcl
   accounts = {
     "200000000002" = "main"
     "843079023036" = "stag"
     "400000000004" = "dev"        # new
   }
   ```

5. **Add a `dev` key to every per-environment map.** There are **13** of them in `tf/main.tf`, and
   they are deliberately easy to find:

   ```bash
   grep -n '\[local\.env\]' tf/main.tf
   ```

   A map missing the new key fails at plan with `The given key does not identify an element in this
   collection value`. That is the intended behaviour, not a trap: adding an environment should force
   a decision about its CIDR, its node sizes, its budget and its retention, rather than silently
   inheriting production's.

   The five `local.env == "prod"` switches (NAT per zone, flow logs, ECR endpoints, WAF, ArgoCD HA)
   need no edit — a new environment gets the non-production behaviour until you say otherwise.

6. **Pick a non-overlapping CIDR.** Existing: `10.20.0.0/16` production, `10.30.0.0/16` staging.
   Overlapping ranges are free to avoid now and expensive once anything is peered.

7. **Apply**, two-phase for the first run.

Nothing else changes. There is no new directory, no copied module, no second root — which is the
whole point of [0001](docs/decisions/0001-one-stack-env-from-credentials.md).

### Common changes

| You want to | Edit |
| --- | --- |
| Change a value for one environment (node size, budget, retention, CIDR) | the `{ prod = …, staging = … }[local.env]` map at that call site in `tf/main.tf` |
| Change a value for **all** environments | the variable's `default` in `tf/modules/<module>/variables.tf` — that is what a default means here |
| Add a node pool (arm64, GPU, a noisy tenant) | another entry in `node_groups` in `tf/main.tf`; everything but size has a default |
| Add a merchant custom domain | `local.merchants` in `tf/main.tf`; the hostname is built as `checkout.<domain>` |
| Add a secret container | `secret_names` default in `tf/modules/secret/variables.tf`. Never add the value — Terraform creates containers only, so no secret material reaches state |
| Change what ArgoCD deploys | `charts/platform/values.yaml` — a **pull request, not an apply**. Terraform installs that chart once and then ignores it ([0007](docs/decisions/0007-two-helm-releases-then-gitops.md)) |
| Upgrade ArgoCD itself | `argocd_chart_version` default in `tf/modules/gitops/variables.tf`. This one *is* an apply: it is the one component that cannot self-manage |
| Upgrade Kubernetes | `kubernetes_version` at the cluster call in `tf/main.tf`; check the EKS version lifecycle first, since leaving standard support multiplies the control-plane rate |
| Bump a public module | the `?ref=<sha>` in that module's `source`, plus the row in `docs/supply-chain-pins.md`. Read the pinned tag's `variables.tf` before trusting an input name across a major |
| Pause production deploys | set the SSM parameter named by `guardrails` to `false`. No Terraform: the value is `ignore_changes`d precisely so an incident response is not a code change |
| Harden or rotate state | `tf/s3_state`, by a human, with that account's credentials |

### When it fails

| Symptom | What it means | What to do |
| --- | --- | --- |
| `init`: `AccessDenied` reaching the bucket | the credentials do not belong to the account that owns that state bucket | check which role you assumed; this is the interlock working, not a bug |
| `plan`: `The given key does not identify an element in this collection value` | either the authenticated account is not in `locals.accounts`, or a per-environment map has no entry for this environment | add the account, or add the missing key |
| `plan` wants to replace `terraform_data.env_lock` and refuses on `prevent_destroy` | this state was written as a different environment than the credentials belong to — a restored backup, a copied state object, a mis-pasted backend file | stop. Work out which of the two is wrong before touching anything else |
| Plans show the wrong environment's resources | `.terraform/` still holds the previous backend | re-run `init -reconfigure` with the right backend file |
| Helm or Kubernetes provider reports an unknown host on a fresh account | the cluster does not exist yet | the two-phase apply above |
| A merchant hostname sits `pending_validation` | the merchant has not pointed DNS at us yet | expected; it is surfaced rather than waited on, because Terraform cannot make someone else change their DNS |

### How CI artifacts flow into deploy

Implemented in [`.github/workflows/`](.github/workflows). The summary below is the contract; the
files carry the detail inline.

Note what the pipeline does **not** do: read `terraform output`. There are no root outputs, because a
pipeline cannot use them to discover the credentials it needs *in order to run* Terraform. The role
ARN and registry URL are conventions the workflow builds from the account id and region it already
has (`zenith-<env>-deploy`, `<account>.dkr.ecr.<region>.amazonaws.com/zenith/checkout`), and the
modules derive the same strings from the same inputs.

1. **Build** on merge. The deploy role is assumed through GitHub OIDC; its trust policy pins the
   repository, the GitHub Environment and the exact workflow file, so no other workflow can obtain
   it.
2. **Scan and sign** before publishing: Trivy fails the build on HIGH/CRITICAL, cosign signs the
   image and its SBOM and provenance attestations.
3. **Publish by digest** to that account's registry. Tags are immutable; the digest is what travels.
4. **Promote** by writing the digest into the environment's GitOps overlay through the GitHub API, so
   the commit is signed by GitHub's web-flow key and ArgoCD's `signatureKeys` check accepts it.
5. **Deploy** is ArgoCD pulling that commit — the pipeline never holds cluster credentials. Argo
   Rollouts runs the canary and its analysis gates the progression.
6. **Gate** production behind the GitHub Environment's approval *and* the SSM pause switch: if a cost
   guardrail set it to `false`, the promotion refuses.
7. **Health-gate** each environment from outside, over the public hostname
   (`scripts/healthgate.sh`): the new digest must appear, hold its error budget for the window, and
   **still be serving at the end** — which is what distinguishes a completed rollout from a canary
   that Argo Rollouts aborted underneath the pipeline.
8. **Record** the digest as known-good only once that gate has passed, and **roll back** to that
   record on failure — automatically from `deploy.yml`, or by hand with
   `scripts/rollback.sh main "<reason>"`. Rollback holds no cloud credentials and has no approval
   gate, because a gate on the recovery path is a gate on the recovery; what keeps it safe is that
   it can only return to a digest this environment has already run successfully.


## Verification

What has actually been checked, and how — since nothing has been run:

- **Module interface cross-check.** A script parses every module's `variable` blocks and compares
  them with what the root passes, and resolves every `module.x.y` reference against the module's real
  outputs. Current result: nine modules, zero missing required inputs, zero unknown inputs, zero
  dangling output references.
- **Root invariant.** `tf/*.tf` contains no `resource` blocks, no `variable` blocks and no outputs —
  the root orchestrates and nothing else.
- **No secrets, no state, no brief.** `git log --all --name-only | grep -i '\.pdf$'` is empty, as are
  any `*.tfstate` or `*.tfvars`; the ignore rules are there to keep it that way.
- **Upstream inputs read from the pinned commit**, not from documentation, for both public modules —
  v6 and v21 are both majors with renamed inputs.
- **Provider schema read from the provider** for Cloudflare v5, because v4 examples do not work
  against it.
- **Every workflow, action, chart value and ruleset parsed** with a YAML/JSON parser. That catches
  syntax, not semantics — a misspelled key is still a misspelled key — so it is a floor, not a pass.
- **Every shell script parsed** with `bash -n`, and every Go file with `gofmt -e`.
- **Pin audit.** No `uses:` without a 40-character commit SHA, no `FROM` or `# syntax=` without a
  digest, no `git::` module source without `?ref=<sha>`. The same three greps run as a blocking job
  in `validate.yml`, so the promise in `docs/supply-chain-pins.md` is machine-enforced rather than
  aspirational.
- **Cross-reference check.** Every `scripts/*.sh`, every local composite action and every reusable
  workflow referenced from `.github/` resolves to a file that exists, and every `path` in the
  platform chart's `apps` list resolves to a directory with a `kustomization.yaml`.
- **Strict YAML parse.** `scripts/check-yaml.py` parses every YAML file in the repository and
  **refuses duplicate keys**, because YAML's last-one-wins rule is silent. It found one while the
  chart was being written — a second `webhook:` block that discarded the first — and it now runs as
  a blocking job in `validate.yml`.
- **Rendered, not just parsed.** The chart and both overlays were rendered locally (see the register
  below), which is what caught the kustomize name-reference bug.

Not yet verified, and it matters: everything that needs a cluster, and `apply` of any kind.
A `plan` has since been run against the staging account and is recorded in
[`docs/plan/`](docs/plan/); it also settled the acyclicity of the `default_tags` alias pattern
([0003](docs/decisions/0003-default-tags-via-alias.md)). (`terraform fmt` and `validate` have since been run
and are recorded below; this sentence named them for longer than it was true.) Everything that needs a runner — the Go build and tests, the image build, both scanners, the DAST
job and the `.golangci.yml` schema. The pipeline is written; it has never executed.
Those are audit tiers T1, T2 and T4 — see the register below.

## Deviations from the brief

Every place this repository does something other than what the brief's wording
says, in one table, because a reviewer checking the brief against the repo should
not have to find these scattered across six documents. Each is a decision with a
reason, not an oversight — and two of them are worse for the submission than
compliance would have been, which is why they are here rather than argued away.

| The brief says | What is here | Why |
| --- | --- | --- |
| "Karpenter for scale-out" | **EKS Auto Mode**, which is AWS-operated Karpenter — the same `karpenter.sh/v1` NodePool API with the controller, node AMIs, node IAM role, instance profile and interruption queue operated by AWS | [0002](docs/decisions/0002-auto-mode-over-karpenter.md), with a three-step unwind path. `karpenter.sh/discovery` tags are kept on the subnets so unwinding is not a network change |
| "AWS Load Balancer Controller ingress" | Auto Mode's built-in **`eks-auto-alb`** IngressClass. No controller Helm release anywhere | Same record. The brief's requirement is met by the AWS-operated equivalent, stated rather than quietly substituted |
| `envs/{staging,prod}` as two root modules | **one root**, with `tf/envs/{main,stag}/` holding backend configuration only | Two roots duplicate the stack and then rely on review to keep the copies honest, which is how staging stops resembling production. [`tf/envs/README.md`](tf/envs/README.md), [0001](docs/decisions/0001-one-stack-env-from-credentials.md) |
| environments named `staging` and `prod` | **`stag` and `main`** | One string per environment. `local.env` is simultaneously a map key, a component of `local.name`, and the environment in the deploy role's trust policy — so two names kept in agreement by review is an `AssumeRoleWithWebIdentity` failure waiting to happen. [`tf/envs/README.md`](tf/envs/README.md) |
| "Postgres: stub variable only" | **the full instance** — Multi-AZ, IAM auth, dedicated CMK, isolated subnets | Exceeds the ask. The honest part is what is still missing: the app cannot generate an IAM auth token without breaking its zero-dependency property, and the Postgres role the grant names must be created with SQL. [`tf/modules/rds/README.md`](tf/modules/rds/README.md) |
| "publish to ECR with sha + semver tags" | both tags are produced, but **promotion is by digest** — the same digest from one build travels to both registries | A tag is a pointer that can move; a digest is the bytes. A `v*` tag adds a semver pointer to a digest already in each registry rather than rebuilding, because a second build of the same source is different bytes |
| "Staging promotion: manual approval gate" | **no manual gate before staging**, deliberately | The change was already reviewed and validated as a pull request; an approval in front of staging moves the decision to somebody with no new information. Prod keeps its gate. This is the clearest deliberate non-compliance in the submission |
| "Git-revert the ArgoCD target" | a **forward commit** that writes the known-good digest back, not `git revert` | `git revert HEAD` after two bad deploys rolls back to the other bad deploy. The known-good record is the correct target, and it is allow-listed against every historical version of that file so rollback cannot be used as an unapproved deploy |
| "P95 ≤ 300 ms **at the ingress**" | measured **in the Go handler**, so ALB queueing and TLS termination are excluded | ALB latency is in CloudWatch, which nothing here scrapes. Disclosed in the rule file itself, in `dashboards.md` and in the register — it is the number the service can actually be held to today |
| "run `terraform plan` and include the output" | a plan that **does not complete** — 149 resources planned, 4 errors | Two structural blockers, both predicted in writing: the two-phase apply, and a bootstrap key `tf/s3_state` creates. [`docs/plan/`](docs/plan/) |

Two of these would read better as compliance and are left as they are: the
absent staging approval gate, and the in-handler P95. Changing either to match
the wording would make the submission look more complete and the platform
slightly worse.

## Mock & Non-Execution Register

Undisclosed mocks are worse than disclosed ones, so here is all of it.

### Stubs and placeholders — things that need a real account, org or zone

| What | State | What would ship next |
| --- | --- | --- |
| **Postgres** | **built, beyond what the brief asked for.** The brief wanted a stub variable; [`tf/modules/rds`](tf/modules/rds) provisions the instance — Postgres 17.12, Multi-AZ in production, IAM authentication, a dedicated CMK, `rds.force_ssl`, in the isolated subnet tier with no egress rule at all. What is *not* done: the application has no database code and cannot generate an IAM auth token without either the AWS SDK or a hand-rolled SigV4 signer, which costs the zero-dependency property the supply-chain story leans on; the Postgres role the `rds-db:connect` grant names must be created with SQL out of band (`CREATE USER checkout; GRANT rds_iam TO checkout;`) and until then a login fails as a missing role rather than a permissions error; and there is no read replica, since Multi-AZ gives availability and not read capacity. All three in [`tf/modules/rds/README.md`](tf/modules/rds/README.md). Intended shape: `db.r6g.large` Multi-AZ in production and `db.t4g.medium` single-AZ in staging, in `modules/vpc`'s **isolated** subnets (no NAT, no internet gateway), IAM database authentication so there is no password to rotate or leak, 14/7-day backup retention | the `aws_db_instance`, its subnet group in the isolated tier, PITR, and an `rds-db:connect` grant on the service's IRSA role. The rollback design that depends on it is in [`docs/technical-questions.md`](docs/technical-questions.md) |
| **Account ids and Cloudflare zone/account ids** | `PLACEHOLDER` values in `tf/main.tf`, `tf/modules/cicd-identity`, **`policy/constraints/checkout-images.yaml`** (the allowed-registry pattern pins the two account ids) and **both `gitops/apps/checkout/overlays/*/kustomization.yaml`** (the image's `newName`). Security-relevant, not cosmetic: they appear in trust policies and in an admission constraint, and the four have to move together. The **GitHub org/repo is no longer a placeholder** — it is `sudores/test-task_netz.com` in the chart's `repoURL` and `sourceRepos`, both module defaults, Ratify's `certificateIdentity` and the Go module path, which is why those six had to move in one change: a chart pointing at the real repository while Ratify's literal identity names another rejects every image at admission | real values |
| **Merchant custom hostname** | **nothing is created on a first apply, and the earlier wording hid that.** `local.merchants` names one `PLACEHOLDER` domain and the module builds a `cloudflare_custom_hostname` with a DV certificate from it, but `enable_saas` requires `origin_hostname`, which the root never passes because the ALB does not exist until ArgoCD reconciles the Ingress — *after* this stack runs. So the custom hostname, the SaaS fallback origin and both DNS records are `count`/`for_each`-ed to zero. The two-phase sequence is deliberate ([`tf/modules/edge/variables.tf`](tf/modules/edge/variables.tf)); what was wrong was a row implying the resource exists and is merely unissued | pass `origin_hostname` on the second apply, or let external-dns own the records from inside the cluster; then the hostname lifecycle driven by merchant onboarding, with status surfaced as an alert |
| **`.terraform.lock.hcl`** | ~~does not exist~~ **now committed** for both roots, `tf/` (7 providers) and `tf/s3_state` (1), with multi-platform `h1:`/`zh:` hashes. `terraform.yml` uses `-lockfile=readonly`, which fails closed rather than silently re-resolving. Kept as a row rather than deleted because the register's job is to show what moved | `terraform providers lock -platform=…` (audit tier T2) |
| **`flake.lock`** | does not exist, because writing it requires evaluating the flake and no `nix` command was run. The nixpkgs input is pinned by revision, so it is an immutable pointer without a receipt — not yet the reproducibility a locked flake gives | `nix flake lock`, then commit it |
| **ArgoCD GPG key material** | `gpg_public_keys = {}`. The key *id* in the chart is GitHub's real published web-flow key; the unfilled thing is the key material Terraform loads. The module now refuses to install signature enforcement with an empty map rather than syncing nothing | load the real key in the same change that turns enforcement on |
| **Ruleset bypass actor id** | `.github/rulesets/main.json` carries the GitHub Actions app as a bypass actor with `actor_id: "PLACEHOLDER"` — deliberately a *string*, so applying the ruleset fails with a type error rather than silently installing a bypass for an integration nobody verified | `gh api /repos/$OWNER/$REPO/installations` to resolve it |
| **Alert subscribers** | one `PLACEHOLDER` address on both security topics. An SNS email subscription stays in `PendingConfirmation` until a human clicks a link while Terraform reports it created, so "the alert topic has a subscriber" is not a claim this configuration can make | real addresses, confirmed, plus a second channel that is not email |
| **CODEOWNERS teams** | `@zenith-ai/*` do not exist — confirmed read-only (`gh api orgs/zenith-ai` → 404). GitHub **silently ignores** an entry naming a non-existent team, so these lines currently require nothing. `scripts/check-codeowners.sh` now fails on it, deliberately **not** as a required status check: red on every pull request for a known reason teaches people to route around checks | create the teams, then add `{ "context": "codeowners" }` to `required_status_checks` in the same change |
| **`.github/allowed-signers`** | `github-actions[bot]`, `web-flow` and one `PLACEHOLDER` human login | the real platform team logins; an empty list fails the check closed rather than permitting everyone |
| **GitHub Environment variables** | the pipeline reads `vars.AWS_DEPLOY_ROLE_ARN`, `vars.AWS_TERRAFORM_ROLE_ARN` and `vars.AWS_REGION` from the `staging` and `prod` Environments. They cannot live in the repository: the ARNs contain an account id, and the Environment is what carries the approval gate | set them per environment, with required reviewers on `prod` |
| **Rulesets** | written as JSON, never applied — applied by a human with admin through the API, deliberately not by a pipeline that could then rewrite its own constraints | apply both, then confirm with `gh api .../rulesets/rule-suites` that they are actually blocking things |
| **`TENANT_HOSTS`** | set in prod from `local.merchants`, but no Ingress rule exists for that hostname in either overlay, so the host→merchant binding cannot match today | the edge supplying tenant identity as a header derived from the custom hostname |
| **OWASP Core Ruleset** | not deployed: its id could not be verified against Cloudflare's documentation | read the id from the account's ruleset listing, then a paranoia and scoring pass before it goes in front of a JSON API |
| **Ratify chart version inferred** | `1.4.9` is the project's latest GitHub release; the chart is OCI-only and anonymous tag listing was refused | `helm show chart oci://…/ratify --version 1.4.9` before the first install |
| **Cloudflare API token delivery** | documented in `tf/modules/edge/README.md` and unbuilt: `CLOUDFLARE_API_TOKEN` appears only in a comment in `tf/providers.tf`, no step in `terraform.yml` or the `terraform-session` action reads it from Secrets Manager, and the `cloudflare` secret container holds no value — so an apply fails at the Cloudflare provider | a step in `terraform-session` that reads the secret and exports the variable; the exec role can already do it |
| **Cloudflare origin failover** | not built. `tf/modules/edge` has no load balancer, monitor or origin pool — the Cloudflare for SaaS *fallback origin* is where custom-hostname traffic goes, not a health-checked failover target. One region and one cluster, so there is also nothing to fail over *to*: an origin outage is a platform outage | a second origin, then a `cloudflare_load_balancer` with a monitor on `/healthz` and two pools — after the shared zone is split per environment, since a `kind = "zone"` ruleset already has two states contending over it |
| **The break-glass procedure needs an API endpoint that does not exist** | containment is `kubectl -n argocd scale statefulset/argocd-application-controller --replicas=0`, and `endpoint_public_access` now defaults **false** with no override — so nobody on call can reach the API to run it. This is the sharpest consequence of fixing the endpoint, and it is the same step that would stop a from-scratch rebuild at phase two | one of the access paths in `tf/modules/eks/README.md`; the ephemeral in-VPC executor is the preferred one and doubles as the fix for the two-phase apply |
| **Recovery depends on GitHub Actions being up** | `main` requires a pull request with a code-owner approval and status checks, and the only bypass actor is the Actions app — so if Actions is unavailable a human cannot hand-commit the overlay either. The remaining options are a repo admin editing the ruleset, or in-cluster intervention | not a procedure yet; recorded so nobody spends ten minutes discovering it mid-incident |
| **Log destination** | the OTel collector runs as a DaemonSet with logs collection and Kubernetes enrichment on, and the `observability` namespace drops to Pod Security `baseline` specifically to allow its host-filesystem access — but there is no backend, so the exporter is now explicitly `debug` and the records are counted and dropped. Declared rather than accidental, which it was | an exporter and a backend (VictoriaLogs, since the VictoriaMetrics stack is already in that namespace), `file_storage` plus a `sending_queue` so a collector restart does not lose what it buffered, and a redaction processor — the collector being the right chokepoint for it on a checkout path |
| **Auto Mode node pools** | only the two built-in pools (`system`, `general-purpose`). No `NodePool` or `NodeClass` exists, so instance-type selection, consolidation policy, disruption budgets and node expiry are all AWS defaults — the largest cost lever in the platform is unexercised | a `NodePool`/`NodeClass` as an ArgoCD Application, starting with a size ceiling and an explicit consolidation policy |
| **Cost allocation on EKS** | `default_tags` covers only Terraform-created resources, so the ALB, the CSI-created volumes and Auto Mode's nodes and ENIs are untagged, and nothing reads the ownership labels `policy/` enforces | `alb.ingress.kubernetes.io/tags`, a tagging `StorageClass`, a custom `NodePool`/`NodeClass`, and EKS split cost allocation data |
| **CloudTrail data-event scope** | the selector excludes the trail's own bucket but not the account log bucket or the state bucket, so it bills per event for the access logs generated by the very reads it watches | add both to the exclusion list, or scope the selector to the assets bucket by ARN prefix |
| **Edge asset cache has no origin** | the `/assets/` cache rule is configured, but the ALB is the only origin, the service registers no `/assets/` route, and `app/main.go` stamps `Cache-Control: no-store` on every response — so a service-side implementation would be refused by the rule's `respect_origin` mode and cache nothing | front the bucket from Cloudflare for that prefix, or add the route and scope `no-store` to the API paths first |
| **Cost figures** | `COST_NOTES.md` contains no dollar totals anywhere: no account, no usage data, so it reasons about pricing models and relative magnitude only. Auto Mode's per-instance management fee and AWS Budgets' forecast-history requirement are both marked unverified | read both off the pricing page and the account, then quantify the fee against the managed pool's floor |
| **Postgres backup and DR are configured but unrehearsed** | `ON-CALL.md` carries frequency, retention, PITR, encryption, delete protection and a restore procedure, and every number now traces to a resource in [`tf/modules/rds`](tf/modules/rds) rather than to a register row. What has not happened: nothing is applied, no restore has ever been run, and there is no cross-account snapshot copy | the `aws_db_instance` and its backup configuration, then the quarterly restore rehearsal — until one has been run, a restore procedure is an intention |
| **No game day** | nothing in `ON-CALL.md` has been executed against a live cluster: the rollback has never been exercised, the break-glass procedure never performed, no restore ever attempted. No RTO or RPO is stated anywhere, deliberately — measuring them is part of the exercise | the timed actions listed at the end of `ON-CALL.md`, with every command that did not work as written fixed in the same pull request |
| **Two-party control on break-glass** | not expressible in IAM: a trust policy evaluates one principal. The role exists with fresh-MFA trust, a one-hour ceiling and an alarm on use, but there is no human principal in either account — only the root user can assume it | an IdP group with an approval step in front of it, Systems Manager Change Manager, or the role in a separate account with different admins |
| **Grafana dashboards** | specified as panels-with-queries in `dashboards.md` — 31 PromQL blocks, every identifier machine-audited against what the service emits. No dashboard JSON and no provisioning ConfigMap, so Grafana arrives with the chart's upstream dashboards only | one `ConfigMap` per dashboard in `gitops/platform/observability`, labelled `grafana_dashboard: "1"` for the chart's sidecar |
| **SLO rules still unevaluated** | `promtool check rules` is now a blocking gate, so the expressions are syntax- and type-checked. What remains unrun is `promtool test rules` — the pass that catches a *wrong* expression rather than an invalid one — because it needs unit-test files with a synthetic series feed, and promtool is not installed in this environment either | rule unit tests with a synthetic feed, which is what would have caught the denominator defect offline instead of a careful read |
| **No Alertmanager receiver** | seven alerts carry `severity: page` / `ticket` and there is no receiver, route or inhibition rule anywhere in this repository, so a firing alert reaches nobody. The same shape as the budget topic that had no subscription | an Alertmanager configuration with routes matching those severity labels, and a dead-man's-switch route |
| **Absolute request rates are doubled** | the scrape selector matches both the stable and canary Services, both expose the `metrics` port deliberately, and Rollouts points both at the same ReplicaSet in steady state — so every pod is scraped twice. Ratios and quantiles are immune (numerator and denominator double together), but a traffic graph halves when a rollout starts and doubles when it ends, and `CheckoutDigestFailing`'s `> 0.2` floor is effectively 0.1 | drop the `service` label with `metricRelabelConfigs`, or scrape pods with a `VMPodScrape` — verify against a running cluster first, since this rests on the operator supplying that label |
| **No traces at all** | stdlib-only service, hand-rolled Prometheus endpoint, no SDK, no `TracerProvider`, `traceparent` nowhere — so latency has no decomposition into edge, ALB, handler and database. This is the largest observability gap and it is a deliberate consequence of the empty dependency graph | `otel` + `otelhttp`, `otelsql` once Postgres exists, `traceparent` injected at the edge, tail sampling — accepting that it ends the no-dependencies property the supply-chain story rests on |
| **Sentry not integrated** | no SDK, no DSN, no mention in the repository. The boundary, the capture points and the PII rules are designed in `dashboards.md` and nothing is wired | DSN through the already-wired-and-unused `ExternalSecret`, `release` set to the image digest, `sendDefaultPii: false`, request bodies never captured, and no cross-tenant `merchant_id` in any payload |
| **Edge and ingress telemetry absent** | no Cloudflare Logpush or Analytics pull, no CloudWatch exporter, ALB access logs not enabled — so WAF blocks, rate-limiter mitigations, ALB queueing and ALB-generated 5xx are all invisible. This is also why the P95 is measured at the service rather than at the ingress | Logpush to the account log bucket, and a CloudWatch exporter or ALB access logs in the metrics pipeline |
| **No synthetic probe of the business endpoint** | `healthgate.sh` runs only during a deploy and probes `GET /healthz`, never `POST /api/checkout`, so there is no continuous black-box check from outside the cluster. `CheckoutNoBusinessTraffic` is the inside-out substitute and needs a traffic threshold guessed rather than measured | a scheduled workflow or Cloudflare Worker posting a synthetic checkout against a reserved merchant id — the control that would need no threshold at all |
| **A namespace per tenant tier** | the tenant AppProject has one destination namespace, so a second merchant tier would share `checkout` | a namespace, a project and a secret prefix per tier, generated from the same list the ApplicationSet uses |

### Controls that are partial, with the gap named

These are the ones worth arguing about in a review, because each is a real control with a real
hole rather than an absence.

| What | The gap |
| --- | --- |
| **The ALB is reachable directly** | the ingress is internet-facing, so an attacker who learns the ALB hostname bypasses Cloudflare and therefore the WAF, the rate limit and HSTS — and the edge publishes a predictable `origin-api.<zone>` convention, so one DNS or certificate-transparency lookup finds it. `tf/modules/edge` now has Authenticated Origin Pull and the inputs for a Cloudflare-IP-only restriction, but **nothing enforces the restriction on the AWS side**. This is the largest exposure in the design, and it is now load-bearing twice: `POST /api/checkout` binds a request to a merchant using the `Host` header, so reaching the origin directly means choosing your own tenant |
| **One cluster-wide External Secrets identity** | it can read every platform secret including `zenith-<env>/cloudflare`, the API token that manages the edge — so the prize reachable from the `checkout` namespace is the control sitting in front of the ALB. The Gatekeeper constraint on secret-path prefixes is a *compensating* control at admission, not isolation. The real fix (a role per namespace trusted from that namespace's own service account, with each `SecretStore` naming its identity) is specified in `charts/platform/README.md` and unbuilt; it would also move the `SecretStore` into the chart, because a role ARN carries an account id |
| **The ruleset bypass is all-or-nothing** | GitHub cannot scope a bypass to a path, so any workflow granted `contents: write` can push arbitrary content to `main` — unreviewed, bypassing required signatures, status checks and code-owner review — and ArgoCD reconciles `main` with `selfHeal: true`. Three jobs hold that grant today; a fourth is a one-line diff. The compensations (`GITOPS_WRITABLE_PATHS` in `scripts/lib.sh`, `main-push-policy.yml`, `commit-signatures.yml` on push) are **detective only**, and they rest on CODEOWNERS gating `/.github/` and `/scripts/` — which currently requires nobody. The preventive answer is a separate GitOps repository |
| **Service Control Policies** | deliberately not managed here, and the platform is not correct without them — a boundary may not be managed by the thing it bounds. Nothing in this code can verify they exist, because a principal cannot read the policies that constrain it. See [0010](docs/decisions/0010-organization-scps-out-of-scope.md) |
| **The account trail can be reconfigured by the account** | an organisation trail is the version of this control the watched account cannot touch, and it needs an Organization and a management account, neither of which exists here. `organizations:*` is denied to the pipeline. The boundary denies deleting and stopping the trail, not updating it |
| **AWS Config is absent, on cost** | deliberately, with the reasoning and the reversal trigger in `tf/modules/detection/main.tf` rather than inferred from the absence: it bills per configuration item, against Auto Mode continuously replacing nodes, ENIs and volumes |
| **Node hardening covers the minority pool** | IMDSv2, a one-hop metadata limit and encrypted EBS are applied to the managed node group. EKS Auto Mode nodes are the *primary* compute and run AWS-managed launch templates this code does not own; `tf/modules/eks/README.md` states precisely what can and cannot be set |
| **The permissions boundary is `Allow *` minus the denies** | it buys inheritance and non-detachability, not a narrower allow surface. Narrowing it from real CloudTrail data with IAM Access Analyzer is the next step, and the document is already within sight of the 6,144-character managed-policy limit while a role may carry only one boundary — so growth means choosing |
| **The log bucket's lifecycle belongs to the pipeline** | the boundary denies deleting the logs and bypassing retention, but the pipeline owns the bucket's lifecycle rules, so it can still expire them in a day. That change is a management event in a trail it cannot reach. Closing it properly means moving the log bucket into the bootstrap stack and losing lifecycle management from the platform stack |
| **State Object Lock is GOVERNANCE, not COMPLIANCE** | an escalated admin with `s3:BypassGovernanceRetention` can still erase versions; the bucket policy restricts that to the recovery identities and the alarm is the control. COMPLIANCE was rejected because it cannot be shortened by anyone including root, and on a bucket the backend versions every run a wrong value is unfixable storage |
| **The us-east-1 alert topic is unencrypted** | KMS keys are regional, so SSE there means a second CMK to protect the name of an IAM API call, and `alias/aws/sns` cannot be granted to EventBridge at all. Scanners will flag it; the justification is the comment, not a suppression |
| **The origin lock is half wired** | `authenticated_origin_pull` is on at the zone (default true, and the root passes nothing), but it is inert until the ALB verifies the certificate, and the zone-level certificate is Cloudflare's shared one. The `origin_lock` output carrying Cloudflare's published ranges is **consumed by nothing** — there is no security group and no ingress annotation anywhere in the tree |
| **No NetworkPolicy anywhere** | `/metrics` on 9090 is off the internet (the Ingress names only the `http` port) but reachable from any pod in the cluster. The shape of the right policy, and why it was not guessed at, is in the ArgoCD lane's note: a policy that selects a pod makes that direction deny-by-default, so it must enumerate the ALB's own ingress too — and whether Auto Mode's CNI enforces NetworkPolicy for these pods was not verifiable offline. A policy that is silently not enforced is worse than none |
| **Two environments' secret prefixes in one constraint** | `checkout-secret-paths` allows `zenith-main/checkout` *and* `zenith-stag/checkout` in both clusters, because `policy/` is plain YAML with nothing to template from. Harmless today, since the other environment's secret is in another AWS account |
| **`admin` and `edit` are not denied** | the roleRef constraint refuses `cluster-admin` and `system:masters`. A RoleBinding to `admin` or `edit` reads every Secret in its namespace and is not refused, because confirming the six upstream charts do not bind them needs the charts rendered |
| **P95 is measured at the service, not the ingress** | the brief specifies the ingress. ALB latency is in CloudWatch, not VictoriaMetrics, so the SLO rule measures from the Go handler inwards and misses ALB queueing and TLS termination |
| **Canary weights are replica-weighted** | there is no traffic router, so Rollouts implements a weight by replica count: with 3 replicas the finest canary is 33%, and in staging with 2 the first step is 50%. The `setWeight` numbers are approximate and the Rollout says so |
| **cosign's version is opaque; Trivy's is not** | this row used to name both. Trivy's is **v0.70.0** — `aquasecurity/setup-trivy` states it in the workflow run log, and `gh api` against the pinned action commit resolves it without running anything, so the local scans were run on that exact version. The claim still holds for `cosign` via `sigstore/cosign-installer`, whose version is chosen inside the action and was not looked up |
| **`.trivyignore` expiry dates are a convention, not a mechanism** | the plain `.trivyignore` format treats everything after `#` as a comment, so an accepted finding does **not** come back when its date passes — which `.trivy.yaml` and `SECURITY.md` both imply it does. Suppression is also repository-wide, so a second unencrypted topic would inherit an acceptance written for the first one, silently. Measured against v0.70.0: `.trivyignore.yaml` is not auto-discovered, only honoured via an explicit `ignorefile:` | switch to `.trivyignore.yaml` with `expired_at` and per-id `paths`, which was verified end to end (changing one `expired_at` to a past date made the finding reappear). Deliberately not taken tonight: it is a two-file atomic change where a non-matching `paths` glob silently un-suppresses a finding, and one of the three globs is unverified |
| **`helm`, `shellcheck` and `python3` in CI** | `helm` and `kubectl` are now pinned, and PyYAML by version and hash. `shellcheck` and `python3` still come from the continuously-rebuilt runner image, so a rebuild can fail a pull request that changed nothing — for these, CI is the unpinned side and no flake can fix it |
| **The Cloudflare provider implies a long-lived token** | `provider "cloudflare" {}` needs an API token with zone-edit rights, which contradicts "no long-lived credentials anywhere in this platform". It is the one standing credential in the design |
| **State archive outside the account** | Object Lock, versioning and the deny boundary protect state *within* the account; nothing survives the account itself. A scheduled `state pull` into an archive in another account, plus cross-region replication for region loss, is what would close it |
| **`ExternalSecret` wired and unused** | the checkout service reads no secret yet, because Postgres is a stub. The `SecretStore` and `ExternalSecret` exist and will populate a Secret nothing mounts |
| **`SHARED_HOSTS` duplicates the Ingress hosts** | a `configMapGenerator` cannot read another resource, so the hostnames are written twice per overlay. A mismatch is a 403 on every checkout rather than a startup failure; the offline cross-check asserts the equality, and making that a blocking CI step is the real fix |

### What was executed, and what still has not been

This section used to say that essentially nothing had been run. That changed: the toolchain was
authorised and the repository has now been built, scanned, rendered, linted and executed. The
results are below, and the honest headline is that **running it found four defects that reading it
had not** — including two caused by changes made earlier in the same work.

Run, with what each one bought:

| Command | Result |
| --- | --- |
| `go build` · `go vet` · `go test` | all pass. The tests written without a toolchain — panic observation, exposition grammar, host→merchant binding, amount bounds — passed unmodified |
| `golangci-lint 2.15.0` | **0 issues**, after fixing 5 unchecked writes it was right about |
| `gofmt -l app/` | clean |
| `docker build` | the image builds at the pinned frontend, builder and distroless digests |
| `docker run` + `curl` | **the end-to-end check this repository never had.** `/healthz` 200, `/readyz` 200, `/version` reporting the digest the manifest injected, `POST /api/checkout` 201, `GET /metrics` on 8080 a **404** (the listener split is real), and on 9090 `http_requests_total{route="POST /api/checkout",status="2xx",digest="sha256:…"}` — the digest **inside** the braces, which is the defect that started this |
| `terraform fmt -check -recursive` | clean |
| `terraform init -backend=false` · `validate`, both roots | `Success!`, after fixing a provider pin set that could not resolve at all |
| `terraform providers lock` ×2 platforms, both roots | `.terraform.lock.hcl` committed for `tf/` (7 providers) and `tf/s3_state` (1) |
| `trivy fs` · `trivy config tf` · `trivy image`, at v0.70.0 | exit 0; the image is clean at the pinned base digest. `.trivyignore` carries three accepted ids, but re-measured with `--ignorefile /dev/null` only **two** still fire — `AVD-AWS-0104` (upstream EKS) and `AVD-AWS-0095` (the us-east-1 SNS topic). `AVD-AWS-0132` raises nothing at any severity now, so that entry is a dead suppression kept only until someone confirms why it stopped |
| `helm lint` · `helm template` | 0 failures, 17 objects |
| `kubectl kustomize` ×5 | both overlays (11 objects each) and all three platform kustomizations build |
| `scripts/check-yaml.py` · `check-manifests.py` · `check-codeowners.sh` | 52 files parse with duplicate keys refused; 39 objects with 3 expected findings; 22 patterns resolving to one owner |
| `bash -n`, `python3 -m py_compile` | every script parses |
| read-only `gh api`, `git ls-remote`, registry and checksum `GET`s | the pins, plus `GOLANG_VERSION` read out of a pinned image's own config blob |

**Still not run, and now for specific reasons rather than a blanket constraint:**

| Command | Why not |
| --- | --- |
| `terraform plan` | **run against the staging account; 149 resources to add, 4 errors, output in [`docs/plan/stag.plan.txt`](docs/plan/stag.plan.txt).** Three of the four original blockers are gone: credentials work, a state bucket exists, and `local.accounts` names the real staging account so `local.env` resolves. What remains is the two-phase stack — the upstream EKS node-group module's `count` depends on values only an apply can know — and one bootstrap dependency, `data.aws_kms_alias.evidence` reading `alias/zenith-cloudtrail`, which `tf/s3_state` creates and which has never been applied here. `apply` has never been run and the stack is two-phase, because the `helm` provider's host comes from a cluster that does not exist. `init -backend=false` plus `validate` is genuinely the ceiling without an account |
| `cosign sign` · `cosign verify` | needs the pipeline's OIDC identity; also the one tool whose version is still opaque |
| `zap-baseline` · CodeQL | CI-only; both now run there for the first time |
| `promtool` | a local install was refused as "download a binary and execute it", which is the correct call. It runs in CI as a pinned release verified against the published checksum |
| `kubectl apply` · `argocd app sync` · `kubectl argo rollouts` · `gator verify` | need a cluster. **Deliberately not run against the clusters that were reachable** — the ambient kubeconfig context is an unrelated personal cluster and the file also holds production EKS contexts, so manifest validation stayed offline, where it proves something about this platform rather than about somebody else's CRDs |
| every `nix` command | would pull derivations onto the machine; the flake stays authored and unevaluated |
| `gh api --method POST /rulesets` | the rulesets are applied by a human with admin, deliberately not by a pipeline that could then rewrite its own constraints |

**Four defects that only running it could find**, in order of how much they mattered:

1. **The Terraform provider pin set could not resolve at all.** `hashicorp/aws` was constrained to
   `>= 5.80.0, = 5.100.0, >= 6.0.0, < 6.0.0, >= 6.28.0, >= 6.59.0` — the upper bounds ours, the
   lower bounds from the pinned public modules (vpc v6.9.0 needs `>= 6.28`, eks v21.30.2 needs
   `>= 6.59`). Nothing satisfies that. The error summary hides it; only the full body names it. No
   parser had ever read this configuration, and `terraform fmt` — the only Terraform gate in CI
   until tonight — formats without evaluating. Fixed by moving the provider to `6.74.0` rather than
   the modules, because two of our modules are written against v6/v21 input names that do not exist
   in the 5.x line.
2. **`trivy fs` does see downloaded modules**, which three places in this repository said it cannot.
   Trivy clones a module's source itself. Measured both ways: with network it scans the pinned
   `terraform-aws-eks` tree and raises a CRITICAL from inside it; with `--network none` that finding
   disappears while the first-party ones remain. The CI failure that prompted the check is the proof
   — the `supply chain` step exited 1 on a finding its own configuration said that step could not
   see. The pipeline was better than its documentation, and the fix was to the documentation.
3. **A compile error, in a change made earlier the same day.** Moving the metrics observation into a
   `defer` left the request-logging block after `ServeHTTP` still referring to variables that had
   moved inside the closure; `go build` says `undefined: route` three times. That single break was
   cascading into four failing jobs. It is the clearest possible illustration of why "verified by
   reading" is a weaker claim than it looks.
4. **A 9.7 MB binary committed into the repository.** `go build ./...` inside `app/` writes a binary
   named after the directory, and the commit that fixed the build used `git add -A app/` straight
   after running it. Untracked and ignored now; the blob stays in history, because excising it means
   rewriting commits already on the remote.

Two earlier offline findings still stand: `kubectl kustomize` found that kustomize does not rewrite
a generated ConfigMap reference for a **Rollout**, so pods would have failed on first deploy with
"configmap not found"; and reading `GOLANG_VERSION` out of the builder image showed `app/go.mod`
declaring a Go patch the repository does not build with.

**What is still unverified, stated plainly.** There are no plan artifacts and no cluster, so nothing
here has been applied, synced or admitted: the IAM policies have never been evaluated by IAM, the
Gatekeeper constraints have never admitted or refused a pod, the SLO rules have never been
evaluated by a series database (`promtool check rules` now parses them in CI, which catches an
invalid expression but not a wrong one), and the ArgoCD sync waves have never ordered anything. A
clean `terraform validate` is also weaker than it looks here: `local.env` derives from
`aws_caller_identity`, so at validate time it is unknown, which defers every variable `validation`
and leaves every `[local.env]` index unchecked — those were checked by hand instead, all thirteen.

### Gates that are red, and why

Every workflow has now actually run, which replaced most of this table's guesses with results. Three
of the four gates listed here previously were **predictions**, and two of those predictions were
wrong — recorded that way rather than quietly rewritten, because a register whose entries are
corrected without saying so is no better than one that was never checked.

| Gate | State |
| --- | --- |
| `main push policy` | **red, and a true positive.** It fails on every direct push to `main` by a human, which is exactly the ruleset-bypass condition it was built to make visible. Making it green means landing work through pull requests, or adding a human as an accepted committer — and the second is switching the control off, so it stays red while this repository is driven by direct pushes |
| `terraform` / `apply staging`, `apply prod` | **red**: the GitHub Environments `staging` and `prod` do not exist, so `vars.AWS_TERRAFORM_ROLE_ARN` and `vars.AWS_REGION` expand to empty strings. They cannot live in the repository — an ARN carries an account id, and the Environment is what carries the approval gate. The job now fails naming the variable and its scope, rather than letting an empty value reach a third-party action that reports `Input required and not supplied: aws-region` about its own input |
| `ci` / `staging` | **red**, same cause, different variable (`AWS_DEPLOY_ROLE_ARN`). `ci`'s `build` job passes; the deploy job stops at the preflight |
| `commit signatures` | **red by instruction.** Signing was switched off for a night of unattended work and the commits will be re-signed; `git log` shows which carry a `gpgsig` header |
| `check-manifests.py` signature assertion | **red, and the only prediction here that held.** All three AppProjects render with no `signatureKeys`, because that is the documented bootstrap state: the key database is empty, and an AppProject requiring a key the server does not have refuses to sync every Application in the project — including the root Application that manages it, so a fix committed to Git could not reach the cluster. `tf/main.tf` sets `require_signed_revisions = false` explicitly and the chart's list is empty, deliberately together. Turning it on is one change that moves both |

**Two predictions that turned out to be wrong**, both in the reassuring direction:

- **`codeowners` is green.** It was red because `@zenith-ai` does not exist — confirmed read-only,
  `gh api orgs/zenith-ai` → 404. The repository actually lives at `sudores/test-task_netz.com`, so
  the honest owner is `@sudores`; all 22 patterns now name it and the check resolves. It has been
  promoted to a required status check, since the documented reason for excluding it ("red on every
  pull request for a known reason") no longer holds. **One consequence to know about:** with a single
  owner, `require_code_owner_review` plus `required_approving_review_count: 1` means no pull request
  can be merged by review, because GitHub does not count an author's review of their own. That is a
  property of a one-person repository rather than something the promotion introduced, and the
  team-per-path mapping is recorded so creating real teams is a substitution rather than a redesign.
- **The predicted EKS public-endpoint finding is gone.** This table used to say `trivy config` would
  flag it. It does not — and this is a pass rather than a coverage gap, which was checked
  specifically: re-run with `--include-non-failures`, `AWS-0040` ("public access disabled") and
  `AWS-0041` ("no open CIDR range for public access") both explicitly **PASS**. The endpoint now
  defaults closed with paired validations making the empty-CIDR state unreachable. The prediction
  was correct when written and has since been fixed by another change.
- **The `terraform.yml` lock-file blocker is gone** too: both roots now carry
  `.terraform.lock.hcl`, so `-lockfile=readonly` has something to read. The trusted-workflow
  `fileexists()` precondition also no longer blocks, because `.github/workflows/terraform.yml`
  exists. What stops that workflow now is credentials, above.

### Two deployment idioms, one of them interim

Platform add-ons are pinned upstream Helm charts in `charts/platform/values.yaml`; the workload is a
kustomize base plus per-environment overlays under `gitops/apps/checkout/`. **The split was not a
design choice.** It fell out of the promotion mechanism — `scripts/gitops-set-image.sh` writes a
digest into `images[0]` and a `configMapGenerator` literal, and the generated ConfigMap's content
hash is what makes a digest change restart the pods at all. kustomize gives that for free.

Declared here because it is the shape of a single-tenant platform wearing a multi-tenant interface:
`workloads.tiers` has one entry, the two overlays diverge by copying with nothing asserting they have
the same shape, and the pipeline addresses two list positions by index with a comment rather than a
constraint standing guard. A second merchant tier means copying a directory tree.

The target is one chart for everything the platform deploys, converging when a second workload
arrives. [0011](docs/decisions/0011-workload-kustomize-is-interim.md) records what that chart has to
replicate — above all that a digest change must still change the pod template, since losing it
produces a deploy that reports success and runs the previous image with every gate green.

### Also absent

No pipeline-run screenshots and no staging URL — both optional in the brief, and both would require
running the thing. No tracing, no RUM and no log pipeline: the service logs structured JSON to
stdout and nothing collects it.

## What is not built yet

Every part of the brief now has its deliverable. What remains is listed above as a gap in a control
rather than a missing file, with two exceptions:

| Brief | Missing |
| --- | --- |
| Part 1 and Part 2 — plan output | **a plan now exists** ([`docs/plan/stag.plan.txt`](docs/plan/stag.plan.txt)) and does not complete: 149 resources are planned and 4 errors remain, both causes named in the row above and in that directory's README. What the brief asks for in Part 1 — a clean plan of the repaired `modules/assets` — is still not produced, because that module is planned only as part of this stack. Environment identity is an STS call, so no root can be planned without real credentials in a real account. An earlier version of this row also claimed `modules/assets` could be planned offline in a throwaway harness and was "available on request"; that contradicted [`docs/part1-terraform-bugs.md`](docs/part1-terraform-bugs.md), which is right — the module reads `aws_caller_identity` to derive its bucket name, so it has no offline path either. `fmt -check` and `validate` are what exist instead, recorded above |
| Optional | pipeline-run screenshots and a staging URL |

One forward reference remains, and it is intentional: `known-good.json` does not exist in either
overlay. It is written by the pipeline after a health gate passes, so seeding it would mean inventing
a digest that was never deployed — and `scripts/rollback.sh` already handles its absence by saying
there is nothing to roll back to. Comments in the Terraform code point at
[`SECURITY.md`](SECURITY.md) and [`COST_NOTES.md`](COST_NOTES.md), and both now exist — though
`COST_NOTES.md` deliberately answers two of those references with pricing models rather than the
figures they asked for, because there is no account and no usage data here and an invented total
presented as an estimate is the worst thing that file could contain.
