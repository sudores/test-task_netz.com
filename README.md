# Zenith AI — multi-tenant checkout platform

Platform slice for a commerce backend that runs checkout, subscriptions and analytics for many
merchants on one shared cluster, each merchant on its own custom domain. AWS (EKS Auto Mode) behind
Cloudflare, delivered by GitHub Actions and ArgoCD, with Terraform as the only thing that touches
AWS.

Two environments, **staging** and **production**, in separate AWS accounts, from **one** Terraform
stack — so staging mirrors production by construction rather than by review discipline.

> **Status.** The Terraform layer, the ArgoCD platform chart and the Part 1 write-up are complete.
> The pipeline, the GitOps manifests, the demo service and the remaining documents are not written
> yet — see [What is not built yet](#what-is-not-built-yet). Nothing in this repository has been
> executed; see the [Mock & Non-Execution Register](#mock--non-execution-register).

## Layout

| Path | What lives there |
| --- | --- |
| `tf/` | the single root stack — wiring only, zero resources |
| `tf/envs/{main,stag}/main.hcl` | per-environment backend configuration (not root modules — see `tf/envs/README.md`) |
| `tf/modules/` | nine modules, each owning resources behind a narrow typed interface |
| `tf/s3_state/` | one-time bootstrap of an account's state bucket — a root, not a module, because it exists to break a cycle; the only Terraform a human runs |
| `charts/platform/` | the single ArgoCD chart: AppProject + root Application + add-ons + ApplicationSet |
| `gitops/platform/` | what ArgoCD deploys that is ours rather than upstream: namespaces and their Pod Security labels, the Ratify trust policy, the SLO rules |
| `gitops/apps/checkout/` | the workload. `base/` is identical everywhere; `overlays/{staging,prod}/` holds the digest the pipeline writes, the hostnames and the replica count |
| `policy/` | Gatekeeper constraint templates and constraints — digest-only images, allowed registries, signatures, resources, ownership labels |
| `docs/decisions/` | decision records for the choices worth challenging |
| `app/` | the checkout service: `/healthz`, `/readyz`, `/version`, `/metrics`, `/api/checkout`. Standard library only, digest-pinned Dockerfile |
| `.github/workflows/` | `ci.yml` (main and tags only), `deploy.yml` (per-environment, called twice), `validate.yml` (every check, on pull requests and main), `commit-signatures.yml`, `rollback.yml` |
| `.github/actions/` | the shared pieces: `build-image` (build + scan) and `ecr-session` (OIDC + crane + registry login) |
| `.github/rulesets/` | the repository's own protections as JSON, with the reasoning — and the one gap GitHub cannot express — in `.github/rulesets/README.md` |
| `.github/CODEOWNERS` | who has to approve what. Only load-bearing because the ruleset requires it |
| `scripts/` | the pipeline's logic, out of YAML: `healthgate.sh`, `gitops-set-image.sh`, `gitops-commit-file.sh`, `app-fqdn.sh`, `rollback.sh` |
| `docs/part1-terraform-bugs.md` | Part 1: the eight defects, what each caused, and the fix |
| `docs/part3-pipeline-debug.md` | Part 3: two root causes, one derivative failure, and the corrected workflow |
| `docs/supply-chain-pins.md` | every third-party pin, how it was resolved, and the exceptions |

## Key Decisions

Eight of them, in full, with alternatives and accepted costs, in
[`docs/decisions/`](docs/decisions/README.md). The four that shape everything else:

### 1. One stack; the environment is derived from credentials, never passed

Backend configuration accepts no interpolation and cannot be read back by the configuration, so a
root module cannot be parameterised by environment. Rather than duplicate the stack per environment,
there is one stack, re-initialised against a different backend file — and the environment is
*derived* by looking the authenticated account up in a map:

```hcl
accounts = { "200000000002" = "prod", "300000000003" = "staging" }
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

### Also decided, and worth a look

`default_tags` through an aliased identity provider to break a provider↔data cycle — **pending
verification** ([0003](docs/decisions/0003-default-tags-via-alias.md)) · root orchestrates while
modules own resources and hide which upstream module they wrap
([0006](docs/decisions/0006-interface-wrapper-modules.md)) · exactly two Helm releases, then ArgoCD
owns the cluster ([0007](docs/decisions/0007-two-helm-releases-then-gitops.md)) · Terraform runs only
in CI, because no human holds a credential that can change production
([0008](docs/decisions/0008-terraform-runs-only-in-ci.md)) · GitHub-hosted runners only, because CI
is the part of a platform most likely to be compromised and therefore the last place to put a
machine inside the VPC ([0009](docs/decisions/0009-github-hosted-runners.md)).

### Staging's deliberate weaknesses

Required by the brief, with the risk owned rather than hidden:

- **No Cloudflare WAF in staging.** Its origin is then protected only by TLS, the ingress and IAM —
  and staging is exactly where unreviewed code lands first, so the environment most likely to
  contain an exploitable bug is the one without managed rules in front of it. Mitigations that do
  apply: no production data, a separate account, the same admission policies, and the same
  IAM-only cluster authentication. `SECURITY.md` will carry the full analysis.
- **One NAT gateway** for the whole VPC, where production runs one per zone. It saves roughly 90 USD
  a month and makes every private subnet depend on one zone staying healthy — a correlated failure
  that arrives during the zone event you are already handling. Acceptable in an environment whose
  job is to be rebuilt; not in the one that takes payments.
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
     "200000000002" = "prod"
     "300000000003" = "staging"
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
| Add a secret container | `secret_names` default in `tf/modules/secrets/variables.tf`. Never add the value — Terraform creates containers only, so no secret material reaches state |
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
   `scripts/rollback.sh prod "<reason>"`. Rollback holds no cloud credentials and has no approval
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

Not yet verified, and it matters: `terraform fmt`, `terraform validate`, any `plan`, the acyclicity
of the `default_tags` alias pattern ([0003](docs/decisions/0003-default-tags-via-alias.md)), and
everything that needs a runner — the Go build and tests, the image build, both scanners, the DAST
job and the `.golangci.yml` schema. The pipeline is written; it has never executed.
Those are audit tiers T1, T2 and T4 — see the register below.

## Mock & Non-Execution Register

Undisclosed mocks are worse than disclosed ones, so here is all of it.

### Stubs

| What | State | What would ship next |
| --- | --- | --- |
| **Postgres** | stub only, per the brief: nothing is provisioned and nothing about it is in Terraform. Intended shape: `db.r6g.large` Multi-AZ in production and `db.t4g.medium` single-AZ in staging, in `modules/network`'s **isolated** subnets (no NAT, no internet gateway), with IAM database authentication so there is no password to rotate or leak, and 14/7-day backup retention | the `aws_db_instance`, its subnet group in the isolated tier, PITR, and a `rds-db:connect` grant on the service's IRSA role |
| **Merchant custom hostname** | one `PLACEHOLDER` hostname with a DV certificate; no real zone, no issuance | the hostname lifecycle driven by merchant onboarding, with status surfaced as an alert |
| **Account ids, Cloudflare zone and account ids, GitHub org/repo** | `PLACEHOLDER` values in `tf/main.tf` and `tf/modules/cicd-identity` | real values; they are security-relevant, not cosmetic — they appear in trust policies |
| **`.terraform.lock.hcl`** | does not exist; versions are pinned but not hashed | `terraform providers lock -platform=…` (audit tier T2) |
| **State archive outside the account** | not implemented. Object Lock, versioning and a deny boundary protect state *within* the account; nothing survives the account itself | a scheduled `terraform state pull` into an archive in a different account, plus cross-region replication for region loss |
| **Break-glass principal fence** | `allowed_principal_arns = []` in `tf/s3_state`, so the state bucket policy has no principal fence yet | populate on a second apply with the exec role and a human break-glass role, once both exist |
| **OWASP Core Ruleset** | not deployed: its id could not be verified against Cloudflare's documentation | read the id from the account's ruleset listing, then a paranoia and scoring pass before it goes in front of a JSON API |
| **ArgoCD GPG keys** | `gpg_public_keys = {}`, so `signatureKeys` enforcement cannot yet be satisfied | load the real key in the same change that turns enforcement on |
| **`job_workflow_sha` pinning** | implemented, defaults to `null` | enable with the two-phase rotation, once break-glass exists |
| **Break-glass access** | not designed. Terraform is CI-only and no human role exists | a human role under MFA whose use alerts, defined in `SECURITY.md` |
| **GitHub Environment variables** | the pipeline reads `vars.AWS_DEPLOY_ROLE_ARN` and `vars.AWS_REGION` from the `staging` and `prod` GitHub Environments. They are not in the repository and cannot be: the role ARN contains an account id, and the Environment is what carries the approval gate | set them once per environment, together with the required reviewers on `prod` |
| **Ruleset bypass for the deploy commit** | `bypass_actors` is empty in `.github/rulesets/main.json`, so as committed the pipeline's digest commit to `main` would be **refused**. Adding the Actions app as a bypass actor is all-or-nothing — GitHub cannot scope a bypass to a path — so the restriction that the pipeline only touches `gitops/apps/**/overlays/**` is enforced by the script and by `commit-signatures.yml` running on pushes, not by the platform. The full analysis is in [`.github/rulesets/README.md`](.github/rulesets/README.md) | a separate GitOps repository, where the pipeline's write access is to a repository containing nothing else |
| **`.github/allowed-signers`** | holds `github-actions[bot]` and one `PLACEHOLDER` human login | the real platform team logins; an empty list fails the check closed rather than permitting everyone |
| **CODEOWNERS teams** | `@zenith-ai/*` teams are placeholders and do not exist. GitHub **silently ignores** a CODEOWNERS entry naming a non-existent team, so these lines currently require nothing | create the teams; the ownership shape is what the file is for |
| **Rulesets** | written as JSON, never applied — they are created by a human with admin through the API, deliberately not by a pipeline that would then be able to rewrite its own constraints | apply both, then confirm with `gh api .../rulesets/rule-suites` that they are actually blocking things |
| **ALB reachable directly** | the ingress is internet-facing, so an attacker who learns the ALB hostname bypasses Cloudflare and therefore the WAF. This is the largest exposure in the design and it is not mitigated | accept traffic only from Cloudflare — their published ranges as `inbound-cidrs`, or a Cloudflare Tunnel so the origin has no public listener at all |
| **Canary weights are replica-weighted** | there is no traffic router, so Rollouts implements a weight by replica count: with 3 replicas the finest canary is 33%, and in staging with 2 replicas the first step is 50%. The `setWeight` numbers are therefore approximate, and the Rollout says so | ALB weighted target groups, once it is confirmed that Auto Mode's built-in controller honours the action annotations Rollouts rewrites |
| **VictoriaMetrics service address** | the canary analysis queries `vmsingle-observability.observability.svc`, derived from the Helm release name. Unverified against a running cluster | confirm on first install; a wrong address makes every AnalysisRun error rather than pass, which is the right failure direction |
| **P95 measured at the service, not the ingress** | the brief specifies the ingress. ALB latency is in CloudWatch, not in VictoriaMetrics, so the SLO rule measures from the Go handler inwards and misses ALB queueing and TLS termination | a CloudWatch exporter, or ALB access logs into the metrics pipeline |
| **ExternalSecret wired and unused** | the checkout service reads no secret yet, because Postgres is a stub. The `SecretStore` and `ExternalSecret` exist and will populate a Secret nothing mounts | mount it when there is a database to connect to |
| **Ratify chart version inferred** | `1.4.9` is the project's latest GitHub release; the chart is OCI-only and anonymous tag listing was refused, so the chart version was not verified | `helm show chart oci://ghcr.io/ratify-project/ratify-chart/ratify --version 1.4.9` before the first install |
| **`.golangci.yml` and `.zap/rules.tsv`** | written, never run, so the linter set and the ZAP tuning are unverified against a real run | first green pipeline settles both; the ZAP rules file deliberately contains no suppressions |

### Not executed in this environment

By explicit constraint. Nothing below has been run, and no output from any of it is reproduced
anywhere in this repository as if it had been:

`terraform fmt` · `terraform validate` · `terraform plan` · `terraform apply` ·
`terraform providers lock` · `go build` · `go test` · `golangci-lint` · `docker build` ·
`docker run` · `curl /healthz` · `trivy image` · `trivy config` · `cosign sign` ·
`zap-baseline` · CodeQL · `helm lint` · `kubectl apply` · `argocd app sync` ·
`kubectl argo rollouts` · `conftest`

Three exceptions, disclosed rather than buried, all of them local renderers reading this
repository's own files with no network access and no third-party code execution:

| Command | What it bought |
| --- | --- |
| `gofmt -e -l -w app/` | the Go parses and is formatted |
| `helm template platform charts/platform` | the chart renders: 15 objects, the sync waves in the intended order, and the install-time ARNs reaching the service accounts through `tpl` |
| `kubectl kustomize gitops/apps/checkout/overlays/{staging,prod}` | both overlays build: 10 objects each, the right hostnames, replica counts and secret paths |

The last one **found a real bug that review would not have.** kustomize rewrites references to
generated ConfigMaps using a built-in table of field paths, and that table does not include a
Rollout — so the ConfigMap was created as `image-identity-5c29g567k4` while the Rollout still asked
for `image-identity`, and the pods would have failed to start on the first deploy with "configmap not
found". Fixed with an explicit `nameReference` configuration
(`gitops/apps/checkout/base/kustomizeconfig/namereference.yaml`), which documents the trap.

Nothing else in the list above was run, and no output from any of it is reproduced anywhere in this
repository as if it had been.

Consequences, stated plainly: the HCL is unverified by a parser, **Terraform formatting has
certainly drifted**, the YAML is schema-unvalidated beyond parsing (every workflow and manifest was
parsed with a YAML parser, which catches syntax but not a wrong key name), and there are no plan
artifacts. The checks listed under [Verification](#verification) are what stands in for them.

Audit tiers that would close the gap, each approvable on its own: **T1** `fmt -check` (local binary,
no network) · **T2** `init -backend=false` + `validate` + `providers lock` (downloads the three
pinned providers from `registry.terraform.io`) · **T4** the acyclicity harness for
[0003](docs/decisions/0003-default-tags-via-alias.md), which needs no credentials because Terraform
cycle-checks the graph before executing anything.

### Also absent

No pipeline-run screenshots and no staging URL — both optional in the brief, and both would require
running the thing.

## What is not built yet

| Brief | Missing |
| --- | --- |
| Part 4 — GitOps promotion | `.github/workflows/terraform.yml` — plan on pull request, apply on merge. Everything else in Part 4 is built |
| Part 5 — observability, security, cost | `dashboards.md`, `SECURITY.md`, `COST_NOTES.md`, `observability/` |
| Part 6 — backups, DR, on-call | `ON-CALL.md` |
| Optional | the six technical questions |

One forward reference remains, and it is intentional: `known-good.json` does not exist in either
overlay. It is written by the pipeline after a health gate passes, so seeding it would mean inventing
a digest that was never deployed — and `scripts/rollback.sh` already handles its absence by saying
there is nothing to roll back to. Comments in the Terraform code still point at `SECURITY.md` and
`COST_NOTES.md`, which is tracked above rather than left for a reviewer to trip over.
