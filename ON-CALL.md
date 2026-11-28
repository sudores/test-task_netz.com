# On-call, backups and disaster recovery

The checkout platform is multi-tenant: one cluster, many merchants, each on its own custom domain.
That shapes everything below. A single merchant's hostname failing is a different incident, and a
different message, from the platform being down — and the response to a bad deploy, a dependency
failure and an edge problem have almost nothing in common, so the first fifteen minutes are mostly
about telling them apart.

The objectives this document exists to defend:

| SLO | Objective | Measured |
| --- | --- | --- |
| Checkout availability | **≥ 99.9%** of requests per calendar month | `checkout:error_ratio5m` and friends, from the service's own counters |
| Checkout latency | **P95 ≤ 300 ms** on `POST /api/checkout` at the ingress | `checkout:latency_p95_5m` — see the caveat below |

Both are rules the cluster evaluates, not numbers in a document:
[`gitops/platform/observability/slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml).
The latency objective is stated *at the ingress* and measured *at the Go handler*, because ALB
latency lives in CloudWatch and not in VictoriaMetrics — so it misses ALB queueing and TLS
termination. The gap is in the README register; while reading this runbook, treat a P95 breach as a
floor rather than the whole number.

> **Status of every command in this document.** None of it has been run against a live cluster.
> There is no cluster here. Every command below was derived by reading the manifests, workflows and
> scripts in this repository — each one is cited, so you can check the claim against the file rather
> than trusting the prose — and several of them are marked as needing access nobody on call has
> today. That is stated once, here, rather than implied away by confident phrasing. See
> [What has not been rehearsed](#what-has-not-been-rehearsed) at the end.

## Before anything: what you can actually reach

This decides which of the procedures below are available to you, so it is worth knowing before the
pager goes off rather than after.

| Thing | Reachable from a laptop or a phone? | Why |
| --- | --- | --- |
| GitHub, via `gh` | **Yes**, with an authenticated account | The rollback is a commit through the GitHub API and nothing else |
| The public hostname (`/healthz`, `/readyz`, `/version`) | **Yes** | Internet-facing through Cloudflare. `/version` is throttled at the edge, not blocked, precisely so this stays possible ([`tf/modules/edge/variables.tf`](tf/modules/edge/variables.tf), `operational_paths`) |
| `/metrics` | **No**, and deliberately | A separate listener on 9090 that the Ingress never exposes ([`gitops/apps/checkout/base/rollout.yaml`](gitops/apps/checkout/base/rollout.yaml)), and blocked at the edge as well |
| The Kubernetes API (`kubectl`, `argocd`) | **No** | `endpoint_public_access = false` and `public_access_cidrs = []` by default, and `tf/main.tf` does not override them ([`tf/modules/eks/variables.tf`](tf/modules/eks/variables.tf)). There is no public endpoint to authenticate to |
| AWS APIs (`aws ssm`, `aws rds`) | Only by assuming a role | No human holds a standing credential. The only human identity in the account is the break-glass role, MFA-gated, and its use is alarmed ([`tf/s3_state/break_glass.tf`](tf/s3_state/break_glass.tf)) |

The consequence is the single most important fact in this runbook: **the fast path out of an incident
is GitHub, not the cluster.** Everything that needs `kubectl` — the break-glass procedure included —
needs an access path that this repository documents and does not build
([`tf/modules/eks/README.md`](tf/modules/eks/README.md), "The access paths, and what each
costs"). Reaching for `kubectl` at 03:00 and discovering there is no endpoint is the failure this
table exists to prevent.

The hostnames are `api.zenith-ai.example` (prod) and `api.staging.zenith-ai.example` (staging), but
those are placeholder domains in `tf/main.tf`. The authoritative answer, read from the manifest that
sets it, is `scripts/app-fqdn.sh main`.

## First fifteen minutes

Every SLO alert carries `runbook: ON-CALL.md#first-fifteen-minutes`, which is this section.

Work down the list. The first three steps are read-only and need no credentials beyond a GitHub
login, which is why they come first: the cheapest action that changes nothing is always the right
one to take while you still do not know what is happening.

### 1. Note the time and the alert name

Write down the wall-clock time you were paged and which alert fired. Both go in the comms update and
the postmortem, and both are hard to reconstruct an hour later. The six alerts and what each one
actually means:

| Alert | Fires on | Severity | What it tells you |
| --- | --- | --- | --- |
| `CheckoutErrorBudgetBurningFast` | `error_ratio1h` **and** `error_ratio5m` above 14.4 × 0.001, for 2m | page | Sustained ~1.44%+ 5xx. At this rate the month's budget is gone in about two days |
| `CheckoutErrorBudgetBurningSlow` | `error_ratio6h` **and** `error_ratio30m` above 6 × 0.001, for 15m | ticket | A slow bleed. It has been true for hours and will still be true in the morning |
| `CheckoutErrorRateHigh` | `error_ratio5m > 0.02`, for 5m | page | The same 2% the deploy health gate and the canary analysis use. A change that would page cannot pass a gate |
| `CheckoutLatencyP95High` | `latency_p95_5m > 0.3`, for 10m | page | P95 past the objective. Measured, not interpolated — there is a bucket boundary at exactly 0.3s |
| `CheckoutMetricsMissing` | `absent(checkout:request_rate5m)`, for 10m | page | **Read this one first.** See step 3 |
| `CheckoutDigestFailing` | `error_ratio5m_by_digest > 0.05` on a digest serving > 0.2 req/s, for 5m | page | Names the failing **image digest**, so it tells you what to roll back to rather than only that something is wrong |

The recording rules underneath them are `checkout:request_rate5m`, `checkout:error_ratio5m`,
`checkout:error_ratio30m`, `checkout:error_ratio1h`, `checkout:error_ratio6h`,
`checkout:latency_p95_5m` and `checkout:error_ratio5m_by_digest`. The alerts are written against
those rather than against raw counters so that a dashboard and an alert reading the same minute
cannot disagree about it — which is the most expensive kind of confusion during an incident.

### 2. Is it actually broken? Ask from outside

```sh
fqdn="$(scripts/app-fqdn.sh main)"          # or api.zenith-ai.example

curl -sS -H 'Cache-Control: no-cache' "https://${fqdn}/version?x=$RANDOM$RANDOM"
curl -sS -o /dev/null -w '%{http_code}\n' -H 'Cache-Control: no-cache' "https://${fqdn}/healthz?x=$RANDOM$RANDOM"
```

The cache-busting query string and header are not paranoia: the edge caches aggressively, and a
cached 200 is a check that cannot fail. The deploy health gate does the same thing for the same
reason ([`scripts/healthgate.sh`](scripts/healthgate.sh)).

`/version` answers `{"revision": "...", "digest": "..."}` and the digest is the `IMAGE_DIGEST` the
manifest injected into the process ([`app/main.go`](app/main.go)). That makes it a real end-to-end
check of what is *running*, through Cloudflare and the ALB and into the pod — not what Git says
should be running. The difference between those two is most of the diagnosis.

If both answer normally and look right, you are probably not looking at a full outage. Check whether
the alert is a burn-rate alert (which lags by design) before escalating.

### 3. Is `CheckoutMetricsMissing` firing?

If it is, **stop treating the silence of the other alerts as health.** Every other checkout alert
divides by a request rate, so when the scrape target disappears the numerator and denominator vanish
together and all of them go quiet at once. Silence then means "healthy" and "blind" at the same
time, and the two are indistinguishable without this alert — which is exactly why it exists
([`slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml), the comment above the rule).

While it is firing, judge the service from `/healthz`, `/version` and the ALB's target health, not
from a dashboard. See [`CheckoutMetricsMissing`](#checkoutmetricsmissing) under common incidents for
the three usual causes.

### 4. Which digest is live, and is more than one?

```sh
for _ in $(seq 1 20); do
  curl -sS -H 'Cache-Control: no-cache' "https://${fqdn}/version?x=$RANDOM$RANDOM" | jq -r .digest
  sleep 1
done | sort | uniq -c
```

This is phase 3 of the health gate, by hand. Two digests in the output means a canary is in progress
or stuck part-way; one digest means the rollout either finished or never started. If
`CheckoutDigestFailing` fired, its `digest` label already names the bad one.

Then compare against what Git says should be running:

```sh
scripts/rollback.sh main "<one line: what you observed>"
```

and **read the first four lines, then abort at the prompt by typing anything other than `prod`.**
That is the cheapest useful action in this runbook. It prints the repository, the environment, the
digest the overlay currently points at, and the recorded known-good digest with its confirmation
time, and then stops and waits ([`scripts/rollback.sh`](scripts/rollback.sh)). It changes nothing
until you type the environment name. It also refuses outright, before asking anything, if the
environment is already on the digest it would roll to — which is itself a diagnosis.

The wrapper needs `gh`, `jq` and mikefarah's `yq` ([`scripts/lib.sh`](scripts/lib.sh)). From a phone
you have none of those; use the GitHub web UI or the raw `gh` calls in
[Rollback](#rollback) instead.

### 5. Is a deploy or a rollout in flight right now?

```sh
gh run list --workflow ci.yml --limit 5
gh run list --workflow rollback.yml --limit 3
```

If a canary is in progress, Argo Rollouts is probably already undoing it. The AnalysisTemplate runs
continuously from the first weight step, measures every 30s, and has `failureLimit: 0` against a 2%
error ratio and a 300ms P95 — one bad measurement aborts
([`gitops/apps/checkout/base/analysistemplate.yaml`](gitops/apps/checkout/base/analysistemplate.yaml)).
So a failing canary is normally reverted within one measurement interval, without anyone doing
anything. Wait one interval before adding a second change on top; two people fixing the same thing
in opposite directions is a worse outcome than thirty seconds of patience.

Note which way the canary weights actually work here, because it changes what "20%" means. There is
no traffic router, so Rollouts implements a weight by replica count: with prod's 6 replicas the
`setWeight: 20` step is one pod, and with staging's 2 replicas the first step is already 50%
([`rollout.yaml`](gitops/apps/checkout/base/rollout.yaml), and the overlays' replica patches). With
3 replicas the finest possible step is 33%. The `setWeight` numbers are approximate and the manifest
says so.

### 6. Classify: bad deploy, dependency failure, or edge problem

The response to these is completely different, so this is the step that matters.

| Signal | Bad deploy | Dependency failure | Edge / WAF problem |
| --- | --- | --- | --- |
| `/version` digest | Changed in the last hour. `CheckoutDigestFailing` names it | Unchanged for days | Unchanged |
| Errors by digest (`checkout:error_ratio5m_by_digest`) | Concentrated on one digest | Spread evenly across digests | Metrics look **fine** — the requests never arrived |
| `checkout:request_rate5m` | Normal | Normal | **Falls off a cliff while the error ratio stays near zero.** Traffic is being stopped in front of the service |
| `/healthz` through the edge | 200, while `POST /api/checkout` 5xxs | 200 — liveness never depends on a dependency, by design ([`rollout.yaml`](gitops/apps/checkout/base/rollout.yaml)) | Non-200, a Cloudflare error page, a 403, a 429, or a TLS failure |
| Response headers (`curl -I`) | Ordinary | Ordinary | `cf-ray` present with a Cloudflare-generated body, or `cf-mitigated` |
| Started when | A `deploy(prod):` commit landed | Nothing changed on our side | A zone setting, a WAF rule or a rate limit changed — or Cloudflare had an incident |
| **Action** | [Roll back](#rollback) | Fix forward. A rollback changes nothing | Cloudflare dashboard and [edge incidents](#edgewaf-problem). A rollback changes nothing |

The decisive question is **"is the fault the image?"** A rollback is only an answer if it is. The
signature of a dependency failure on this platform is errors that do not sort by digest; the
signature of an edge problem is our own metrics looking healthy while the outside world cannot get
in, because a request blocked at Cloudflare never reaches the Go handler to be counted.

One multi-tenant case that looks like an outage and is not: a *single* merchant's custom hostname
failing while `api.<zone>` is perfectly healthy. Merchant hostnames are Cloudflare for SaaS custom
hostnames and can sit `pending_validation` until the merchant repoints their DNS, which we cannot
do for them ([`tf/modules/edge/main.tf`](tf/modules/edge/main.tf)). Check the platform hostname
first; if it is fine, this is the merchant-facing message in
[Comms](#comms-templates), not the platform one.

### 7. Decide: roll back, pause, or escalate

- **Roll back** if a digest changed recently and the errors are attributable to it. One command, no
  approval gate, no cloud credentials. Go to [Rollback](#rollback).
- **Pause deploys** if the cause is cost or capacity, or if you need the pipeline to stop shipping
  on top of you while you work. Pausing does **not** block rollback — go to
  [Pausing deploys](#pausing-deploys) for the code path that proves it.
- **Escalate**, immediately and without working on it alone, if any of these is true:
  - the fix needs the Kubernetes API (nobody on call can reach it — see
    [Before anything](#before-anything-what-you-can-actually-reach));
  - a `zenith-<env>-identity-escalation`, `zenith-<env>-break-glass-used` or
    `zenith-<env>-detection-tampering` alert fired
    ([`tf/modules/detection/main.tf`](tf/modules/detection/main.tf)) — that is a security incident,
    not a reliability one;
  - the state bucket or the evidence bucket is involved;
  - GitHub Actions itself is unavailable, in which case the recovery path described in this runbook
    does not exist.

## Rollback

### The one command

```sh
scripts/rollback.sh main "checkout 5xx after the 14:02 deploy"
```

Without a clone, from anything that can run `gh` — or from the Actions tab in a browser:

```sh
gh workflow run rollback.yml -R <org>/<repo> \
  -f environment=main \
  -f reason="checkout 5xx after the 14:02 deploy"
```

### What it does

It writes the digest recorded in `gitops/apps/checkout/overlays/main/known-good.json` into that
overlay's `kustomization.yaml` as a commit, through the GitHub Contents API so that it carries
GitHub's web-flow signature and satisfies the ArgoCD AppProject's `signatureKeys` check without the
pipeline holding a signing key ([`scripts/gitops-set-image.sh`](scripts/gitops-set-image.sh)).
ArgoCD notices the commit, syncs, and Argo Rollouts rolls to it. That is the entire mechanism:
there is no step that talks to the cluster.

Three values change in that one file — the image's `newName`, its `digest`, and the `IMAGE_DIGEST`
literal in the generated ConfigMap. The last one is what makes `/version` report the new digest, and
also what guarantees a new pod template, because kustomize puts a content hash in the generated
ConfigMap's name.

### What it requires

`gh` and an authenticated GitHub account. That is all. No clone, no cluster, no `kubectl`, no AWS
credentials, no ArgoCD session, no VPN. The workflow declares `permissions: {}` at the top level and
`contents: write` on its single job, with no `id-token` and no `environment:`
([`.github/workflows/rollback.yml`](.github/workflows/rollback.yml)) — so it cannot mint an OIDC
token, and the deploy role's trust policy requires
`sub=repo:<org>/<repo>:environment:<env>` anyway. It is structurally incapable of touching AWS.

The wrapper additionally wants `jq` and mikefarah's `yq`, and will refuse rather than misbehave if
the wrong `yq` is installed — there are two unrelated programs with that name and they take
different languages ([`scripts/lib.sh`](scripts/lib.sh)).

### Why there is no approval gate, and why that is not a hole

There is no approval gate and no cloud credential on this path, because **a gate on the recovery
path is a gate on the recovery**: the one moment you cannot afford to wait for a reviewer is the
moment production is broken.

What replaces the gate is a restriction on the *target*. The digest must appear somewhere in the git
history of that environment's `known-good.json`: with no override, it is whatever that file says
now; with an override, the workflow walks `git log --format=%H -- <path>` and reads the digest out
of every past version, refusing anything that never appears
([`rollback.yml`](.github/workflows/rollback.yml), "resolve the rollback target"; this is why the
checkout uses `fetch-depth: 0`).

And `known-good.json` is written **only** after a health gate has passed — the `confirm` job in
[`deploy.yml`](.github/workflows/deploy.yml) has `needs: [publish, gate]`. So the file does not mean
"the last thing we deployed", it means "the last thing we deployed that then served real traffic
without breaching its error budget".

Put together: this workflow can **un-ship** and cannot **ship**. Getting new bytes into production
still requires `ci.yml`, the `prod` GitHub Environment's reviewers, and the SSM pause switch. Fast
recovery that cannot become an unapproved deploy.

It also targets the known-good digest rather than reverting the previous commit, and that is the
third decision worth defending: `git revert HEAD` is the obvious implementation and it is wrong
after two bad deploys in a row, because it rolls back to the other bad one.

### What it deliberately does not do

- **It does not touch the cluster.** `kubectl argo rollouts undo` and `argocd app rollback` both work
  for about one reconciliation interval — 180s, set in
  [`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf) — and are then reverted, because
  `selfHeal: true` is on and Git still says otherwise. On this platform **Git is the only rollback
  that sticks**, and that is the thing people are most often surprised by.
- **It does not roll back a database migration.** Rolling the image back to a digest that served
  successfully does not roll the schema back to what that image expected. See
  [Migrations: why rollback is not enough](#migrations-why-rollback-is-not-enough) for the
  expand/contract reasoning, which lives with the database rather than here.
- **It does not update `known-good.json`.** That is correct: the file already names the digest you
  just returned to. A second rollback attempt will therefore refuse with "already on", which is the
  honest answer.

### How to verify it worked

The workflow verifies itself, and that step is the one to watch. Its last substantive step runs
`scripts/healthgate.sh <fqdn> <digest> 120 2`, which means: wait up to 180s for that digest to
appear at `/version`, then probe `/healthz` for 120s against a 2% error budget, then take 20 samples
and require at least 90% of them to report the target digest
([`healthgate.sh`](scripts/healthgate.sh)). The window is deliberately short: the target is a digest
this environment has already run, so if it does not come back within a couple of minutes the problem
was never the image.

Then, by hand:

1. **`/version` reports the previous digest**, cache-busted, from outside — the loop in
   [step 4](#4-which-digest-is-live-and-is-more-than-one). This is the real check, because it passes
   through Cloudflare and the ALB exactly as a merchant does.
2. **The alert clears.** `CheckoutErrorRateHigh` and `CheckoutDigestFailing` should clear within
   minutes. The burn-rate alerts will not: `CheckoutErrorBudgetBurningFast` requires
   `checkout:error_ratio1h` to come down, so it can keep firing for up to an hour after the fix is
   live. **Do not read that as "the rollback did not work"** — check `checkout:error_ratio5m`
   instead. More than one incident has been extended by someone rolling back twice because an
   hour-window alert had not caught up yet.
3. **The Rollout's status.** This needs cluster access, which nobody has by default. When somebody
   does: `kubectl -n checkout get rollout checkout` and
   `kubectl argo rollouts status checkout -n checkout`. Treat this as confirmation afterwards, not
   as the signal you act on — the whole design intent is that the external check in (1) is
   sufficient.

### When the rollback itself fails

| What you see | What it means | What to do |
| --- | --- | --- |
| `There is no rollback target. Fix forward.` | `known-good.json` does not exist, so no digest has ever passed a health gate here. This is a first deploy | There is nothing to return to. Fix forward, or pause deploys and take the time |
| `prod is already on <digest>` | The overlay already points at the rollback target, so **the fault is not the image** | Go back to [First fifteen minutes](#first-fifteen-minutes) and re-classify. The script says this in those words for exactly this reason |
| `<digest> has never passed a health gate in prod` | Your override names bytes this environment has not run successfully | Correct behaviour, not a bug. If you genuinely need those bytes, that is a deploy: `ci.yml` and its reviewers |
| `could not commit ... after 3 attempts` | Something else is writing the same file; the script re-reads the branch head and retries rather than forcing ([`gitops-set-image.sh`](scripts/gitops-set-image.sh)) | Look for a concurrent `ci.yml` run. Pause deploys, then retry. `concurrency: rollback-<env>` already serialises rollbacks against each other, but not against a deploy |
| The commit lands and nothing changes in the cluster | ArgoCD is not syncing | [Break-glass](#break-glass-stopping-reconciliation) territory, and the case that needs the Kubernetes API. Escalate |
| Argo Rollouts aborts the rollback's own canary | The known-good digest is no longer healthy — usually because the real fault is a dependency, not the image | Stop rolling. Re-classify. This is the strongest available evidence that the image was never the problem |
| GitHub Actions is unavailable | The one-command rollback does not exist, and neither does any other Git path | See below. This is an escalation, not a procedure |

**The GitHub-unavailable case, stated plainly because it is the real gap.** `main` requires a pull
request with one code-owner approval and seven status checks, and the only bypass actor on that
ruleset is the GitHub Actions app ([`.github/rulesets/main.json`](.github/rulesets/main.json)). A
human cannot hand-commit the overlay. So if Actions is down, the remaining options are a repository
admin editing the ruleset (visible in GitHub's audit log, and a decision somebody should make
consciously) or in-cluster intervention, which needs an API access path that is not built. Neither
is a rehearsed procedure. It is listed here so that nobody spends the first ten minutes of that
incident discovering it.

### Migrations: why rollback is not enough

There is no database yet, so this is a rule rather than a procedure — but it is the rule that makes
the one-command rollback insufficient the day there is one, so it belongs in the runbook now.

`scripts/rollback.sh` returns the **image** to a digest that served successfully. It does not return
the **schema**. Which means every migration has to be safe to run against the previous image, and
that is expand/contract:

1. **Expand.** Add the new column, table or index, and keep writing the old shape as well. Deployable
   on its own, and rolling back to the previous image is still safe because the old shape is intact.
2. **Migrate the readers.** Ship code that reads either shape. Still rollback-safe.
3. **Contract.** Remove the old shape — in a *later*, separate change, only once no image anybody
   would roll back to still needs it.

Three consequences for whoever is on call:

- A deploy containing a destructive migration **cannot** be rolled back by this platform's one
  command, and this runbook will not pretend otherwise.
- Therefore destructive steps ship alone, after the digest that stopped needing them has been
  known-good long enough that rolling past it is not a plan anybody would make.
- During an incident, **"was there a migration in that deploy?"** comes before "roll it back". The
  answer is in the pull request, not in the cluster.

## Pausing deploys

### The switch

An SSM `String` parameter per environment, named `/${name}/deploys_enabled` where `name` is
`zenith-<env>` — so `/zenith-main/deploys_enabled` and `/zenith-stag/deploys_enabled`
([`tf/modules/guardrails/main.tf`](tf/modules/guardrails/main.tf),
[`tf/main.tf`](tf/main.tf)).

```sh
aws ssm put-parameter --name /zenith-main/deploys_enabled --value false --type String --overwrite
```

Its `value` is under `ignore_changes`, which is the whole point: an operator flips it during an
incident and the next `terraform apply` must not quietly flip it back. Terraform owns the
parameter's existence; its value is operational state. Pausing production is therefore an
operational act and not a code change — which is also why it is listed in the README's "Common
changes" table as "No Terraform".

### Who may flip it

Not the pipeline. Both pipeline roles are granted `ssm:GetParameter` on that exact ARN and denied
`ssm:PutParameter`, `DeleteParameter`, `DeleteParameters`, `LabelParameterVersion` and
`UnlabelParameterVersion` on it — the `DenyUnPausingDeploys` and `ReadDeployToggle` statements in
[`tf/modules/cicd-identity/main.tf`](tf/modules/cicd-identity/main.tf). The pipeline can see that it
is paused and cannot un-pause itself. A cost guardrail can therefore stop deploys without anyone
editing a workflow or revoking a role.

Which leaves the flip to an identity outside the pipeline. Today, in this account, that means the
break-glass role or the account root user, because there is no other human identity
([`tf/s3_state/break_glass.tf`](tf/s3_state/break_glass.tf) is explicit about this). Every write or
delete against the parameter raises the `zenith-<env>-pause-switch-written` EventBridge rule into
the security topic ([`tf/modules/detection/main.tf`](tf/modules/detection/main.tf)) — intentional: a
successful write is either an operator stopping deploys, in which case the rest of the team should
hear about it, or an identity that should not exist.

A side effect worth knowing: because the pipeline is denied `PutParameter` here, and creating a
parameter *is* a `PutParameter`, if this parameter is ever deleted, recreating it is a break-glass
apply. The code says so in a comment rather than leaving it to be discovered.

### Does pausing block rollback?

**No.** This was checked against the code rather than assumed, and the code path is short enough to
state completely.

`deploys_enabled` is read in **exactly one place in the repository**: the step named *check the
deploy pause switch* in the `publish` job of
[`.github/workflows/deploy.yml`](.github/workflows/deploy.yml). It reads
`/zenith-${{ inputs.environment }}/deploys_enabled` with `aws ssm get-parameter` and fails the job
when the value is anything other than `true`. It is checked in `publish` rather than later because
the first irreversible act of a deploy is putting bytes in a registry.

`.github/workflows/rollback.yml` does not read it, and structurally cannot: it holds no AWS
credentials (no `id-token: write`, no `environment:`, so no OIDC token and no role to assume) and
makes no SSM call. Its only action is a commit through the GitHub API.
`.github/workflows/terraform.yml` does not read it either.

So a pause stops new bytes and leaves recovery intact — including the automatic rollback inside
`deploy.yml`, which is a `uses:` call to the same `rollback.yml` and therefore equally unaffected.
That is the correct design: if a pause blocked rollback, the cost brake would be a kill switch for
incident response, and this note would be a defect report instead of a confirmation.

Un-pausing is the same command with `--value true`. Before you type it: somebody paused on purpose.
Find out why first.

## Break-glass: stopping reconciliation

The derivation of this procedure, and the reasoning behind each step, is in
[`charts/platform/README.md`](charts/platform/README.md) under "Break-glass: stopping
reconciliation". What follows is the operational form. It was worked out deliberately, and **the
obvious version is wrong**, so read it before you need it rather than during.

### Why the obvious actions do not work

`selfHeal: true` and `prune: true` together mean ArgoCD is the only author: anything applied by hand
is reverted, anything deleted by hand comes back — within the 180s reconciliation interval
([`charts/platform/values.yaml`](charts/platform/values.yaml),
[`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf)). Two consequences:

- **`kubectl delete` does not contain an attacker whose manifest is in Git.** It is reapplied.
  Containment by `git revert` means a pull request, a code-owner review and seven status checks
  during an incident. That is not a containment path.
- **`argocd app set <app> --sync-policy none` on a single Application does not work here.**
  `platform-root` manages every Application and the ApplicationSet, itself with `selfHeal: true`
  ([`charts/platform/templates/root-application.yaml`](charts/platform/templates/root-application.yaml)),
  so a single suspension is reverted by the root within one reconciliation interval. Anyone reaching
  for it mid-incident would watch it undo itself and reasonably conclude ArgoCD was broken.

### The single action

```sh
kubectl -n argocd get sts,deploy                                             # confirm the kind first
kubectl -n argocd scale statefulset/argocd-application-controller --replicas=0
```

Confirm the workload kind before typing the second line. In the `argo-cd` chart this platform
installs, the application controller is a StatefulSet — but some chart versions ship it as a
Deployment, and `scale` against the wrong kind fails rather than silently doing nothing, which is
better but still thirty seconds you did not have.

Why this is the containment action:

- **Nothing undoes it.** Nothing else in this platform reconciles Applications. Terraform installed
  ArgoCD and does not run by itself; the root Application manages `charts/platform`, not Argo CD's
  own workloads.
- **It needs Kubernetes RBAC on the `argocd` namespace only — no ArgoCD RBAC.** Which matters
  precisely when ArgoCD's SSO or its authorisation path is the problem: the server-level `policy.csv`
  in [`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf) has rows only for `platform/*`, so a
  platform admin cannot act on `platform-root` or the tenant applications through ArgoCD at all
  until those rows are added (the exact rows to add are in
  [`charts/platform/README.md`](charts/platform/README.md)). This path does not depend on them.
- **It takes effect immediately**, and after it, `kubectl delete` sticks.

What it deliberately does **not** do:

- **Admission control stays up.** Gatekeeper, Ratify and Pod Security Admission are untouched, so
  the cluster keeps refusing unsigned and untagged images while reconciliation is off. Gatekeeper's
  webhook is `failurePolicy: Fail` ([`values.yaml`](charts/platform/values.yaml)) — on a cluster that
  processes payments, the answer to "the admission controller is unhealthy" is "nothing new starts".
- **Nothing already running is removed.** Scaling the controller down freezes the desired state; it
  does not stop a workload. Delete what needs deleting afterwards.

> **Do not `kubectl delete application …` while the controller is down.** Applications carry the
> `resources-finalizer.argocd.argoproj.io` finalizer and the controller is what processes it, so the
> delete hangs and leaves the object `Terminating` — now with nothing running that can finish it.
> **Delete the offending resources, not the Application.**

One more thing not to do while the controller is scaled down: **do not merge anything that touches
`tf/`.** The platform `helm_release` carries `ignore_changes = [version]` and nothing wider
([`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf)), so an apply that changes anything in
`var.global_values` — the account-specific ARNs built in `local.chart_values` in `tf/main.tf` — runs
a `helm upgrade` that re-asserts the root Application from the chart and undoes a hand-applied
freeze. Scaling the controller to zero survives that, because the `argo-cd` release is a separate
`helm_release` with no diff; it would not survive an ArgoCD chart version bump.

### To suspend one Application instead: order matters

```sh
argocd app set platform-root --sync-policy none      # first, always
argocd app set <application>  --sync-policy none      # then the target
```

**The order is load-bearing.** Suspend the target first and the root reverts it within one
reconciliation interval, silently. Suspending the root sticks, because the only thing that manages
the root is Terraform's `helm_release`, which runs only in CI — subject to the `values` caveat above.

A tenant application is generated by the `workloads` ApplicationSet
([`charts/platform/templates/workloads-applicationset.yaml`](charts/platform/templates/workloads-applicationset.yaml)),
so suspending one means suspending `platform-root` first in any case: otherwise the root reasserts
the ApplicationSet, which reasserts the generated Application.

When ArgoCD RBAC is the obstacle — which, per the `policy.csv` gap above, it is today for
`platform-root` and the tenant applications — the same change through Kubernetes RBAC:

```sh
kubectl patch application platform-root -n argocd --type merge \
  -p '{"spec":{"syncPolicy":{"automated":null}}}'
```

Clearing `automated` rather than setting it false is correct and not a trick: ArgoCD reads an absent
`automated` block as manual-sync-only, and there is no field meaning "automated but not actually".
It is also the identical object that `argocd app set --sync-policy none` writes, so the live freeze
and the committed one look the same to the next responder
([`charts/platform/templates/_helpers.tpl`](charts/platform/templates/_helpers.tpl)).

### Afterwards: the durable, reviewed freeze

```yaml
# charts/platform/values.yaml
syncPolicy:
  automated:
    enabled: false
```

One line, every Application at once, and it renders no `automated` block anywhere. It is the
**follow-up** once the incident is contained, never the containment itself, because it needs a merge
— a pull request with a code-owner approval and seven status checks. A freeze that outlives the
incident should be exactly as visible as the decision to lift it; a freeze you need in the next
ninety seconds cannot wait for review.

## Common incidents

### Canary stuck or aborted

**Symptom.** A deploy does not finish. `/version` reports two digests across repeated samples, or
the pipeline's health gate fails phase 3 with "only N% of traffic is served by …".

**Likely cause.** Three, in order of likelihood. (a) The AnalysisTemplate aborted it, which is the
system working: `failureLimit: 0` against 2% errors or a 300ms P95, measured per revision. (b) The
analysis cannot take a measurement at all — its `isNaN` conditions treat an unavailable metric as a
failure, deliberately, so a VictoriaMetrics outage rejects every canary rather than passing every
canary. The address it queries, `http://vmsingle-observability.observability.svc.cluster.local:8429`,
is derived from the Helm release name and is **unverified against a running cluster**; a wrong
address makes every AnalysisRun error. (c) The canary is receiving no traffic — the
`receiving-traffic` metric exists to say that in plain terms, and it usually means the canary
Service's selector or the scrape config is broken, not the code.

**Action.** Read the AnalysisRun's failure reason before anything else; the three causes have
nothing in common. If it is (a), the canary has already rolled back and the deploy's own automatic
rollback may have fired — check `gh run list --workflow rollback.yml`. If it is (b) or (c), note that
*every* deploy will fail until it is fixed, which is a platform incident disguised as a deploy
incident, and the symptom ("every deploy is rejected") is a long way from the cause. Do not loosen
the `isNaN` conditions to get a deploy out; that converts "we cannot measure" into "it passed".

### CheckoutMetricsMissing

**Symptom.** `absent(checkout:request_rate5m)` for 10 minutes. Dashboards empty. Every other
checkout alert silent.

**Likely cause.** The scrape target disappeared. Usually: the `VMServiceScrape` is pointing at the
wrong port name, the pods are crash-looping, a label was renamed, or the observability stack itself
is down. The port is worth checking first, because the failure is silent by construction — the
scrape config names the Service port **`metrics`** (9090), and the service answers 404 for `/metrics`
on 8080, so a scrape pointed at `http` succeeds, returns nothing, and leaves every SLI series simply
absent ([`gitops/apps/checkout/base/scrape.yaml`](gitops/apps/checkout/base/scrape.yaml), which says
exactly this).

**Action.** Treat the service as unknown, not healthy — the whole reason this alert exists is that
silence otherwise means "healthy" and "blind" at the same time. Verify from outside with `/healthz`
and `/version`, which do not depend on the metrics path at all. Then fix the pipeline: while it is
broken, no canary can pass either (see above), so this blocks recovery as well as observation.

### Error budget burning

**Symptom.** `CheckoutErrorBudgetBurningFast` (page) or `CheckoutErrorBudgetBurningSlow` (ticket).

**Likely cause.** Sustained 5xx. Note what is *not* counted: 4xx is deliberately not an error here. A
merchant posting a malformed body is the API working correctly, and counting it would burn our budget
on somebody else's bug.

**Action.** Fast burn is multi-window by design — `error_ratio1h` **and** `error_ratio5m` must both
be elevated — so if it is firing, something is wrong right now and not merely in the last hour. Go to
[First fifteen minutes](#first-fifteen-minutes) and classify. Slow burn is a ticket on purpose: it
has been true for hours and will still be true in the morning, and waking someone for it trains them
to ignore the pager. Remember the lag when verifying a fix: the 1h and 6h windows keep firing after
the 5m window has recovered.

### Latency breach

**Symptom.** `CheckoutLatencyP95High` — `checkout:latency_p95_5m > 0.3` for 10 minutes.

**Likely cause.** The P95 here is scoped to `route="POST /api/checkout"` so the probes do not dilute
it. Candidates: CPU throttling (the container has `cpu: 100m` requested against a `1` limit, with
headroom on purpose because throttling a checkout handler shows up directly in this number), a
dependency slowing down, or pods packed into one zone after a capacity event.

**Action.** Check whether the digest changed; a latency regression from a deploy is a rollback. If
not, remember what this measurement does not include: it is taken from the Go handler inwards, so
ALB queueing and TLS termination are invisible to it. A P95 breach here is a floor on the number a
merchant experiences, which means an edge-side problem can be real while this alert is quiet — and
this alert firing is never a false alarm about the service itself.

### Edge/WAF problem

**Symptom.** Requests fail from outside while `checkout:request_rate5m` falls off a cliff and the
error ratio stays near zero. Cloudflare error pages, unexpected 403s, or 429s.

**Likely cause.** A rate limit (300 requests per 60s per client IP on the `/api/` prefix, the same
in both environments — staging used to pass `null` and run production's bytes with the throttle
removed, which is now impossible to express). A WAF managed rule. A zone setting. Or an operational
path rule: `/metrics` is **blocked** at the edge and `/version` is **throttled** to 30 requests per
60s ([`tf/modules/edge/variables.tf`](tf/modules/edge/variables.tf)). `/healthz` and `/readyz` are
reachable and unthrottled, which is a choice — the deploy gate polls them.

**Action.** Confirm the shape first: a request blocked at Cloudflare never reaches the Go handler, so
our own metrics look healthy. That signature is the diagnosis. A rollback changes nothing here.

Two zone-level traps worth knowing before touching anything in the Cloudflare dashboard:

1. **Both environments share one zone.** `tf/main.tf` passes the same `zone_id` for prod and
   staging, and a `kind = "zone"` ruleset is the single entrypoint for its phase — so whichever
   environment applied last owns the rules, and `ssl`, HSTS and `tls_client_auth` are zone-wide
   ([`tf/modules/edge/README.md`](tf/modules/edge/README.md), "One zone, two stacks"). A change you
   make for staging lands on production.
2. **Staging has no WAF managed rules at all**, per the brief, which means the environment most
   likely to contain an exploitable bug is the one without managed rules in front of it. If the
   incident is an exploit attempt, staging is the softer target and should be checked too.

### ALB reachable directly

**Symptom.** Traffic arriving at the origin that did not come through Cloudflare: WAF-bypassing
requests, a rate limit that is not being applied, or 403s from the service on an unfamiliar `Host`.

**Likely cause.** This is not a misconfiguration, it is the design's largest known exposure and it is
not mitigated. The ingress is `internet-facing`, so anyone who learns the ALB's hostname — one DNS
lookup, or a certificate-transparency search — bypasses Cloudflare and therefore the WAF, the rate
limit and HSTS ([`gitops/apps/checkout/base/ingress.yaml`](gitops/apps/checkout/base/ingress.yaml)
says so in the file, and it is in the README register).

**Action.** The one mitigation that exists is accidental and partial: `POST /api/checkout` sent to
the ALB's own DNS name gets a 403, because that name is in neither `SHARED_HOSTS` nor `TENANT_HOSTS`
and the service refuses an unknown `Host` before reading the body
([`gitops/apps/checkout/overlays/main/kustomization.yaml`](gitops/apps/checkout/overlays/main/kustomization.yaml)).
It does not protect the other routes. During an incident, the available lever is Cloudflare, which is
not in the path — so treat this as an escalation and a security incident, not a reliability one. The
fix is `alb.ingress.kubernetes.io/inbound-cidrs` from Cloudflare's published ranges, which
`tf/modules/edge`'s `origin_lock` output already carries, or a Cloudflare Tunnel so the origin has no
public listener at all. Neither is built.

### Secret rotation failure

**Symptom.** The `checkout` Secret is stale or missing; the External Secrets operator logs an
`AccessDenied` or an assume-role failure.

**Likely cause.** The operator holds one IRSA identity whose trust policy names exactly one service
account, `system:serviceaccount:external-secrets:external-secrets`, and whose policy lists individual
secret ARNs rather than a prefix ([`tf/modules/secret`](tf/modules/secret);
[`overlays/main/secretstore.yaml`](gitops/apps/checkout/overlays/main/secretstore.yaml) explains why
there is no `auth` block). So: a recreated or rotated IRSA role whose new ARN never reached the
cluster, a missing secret in Secrets Manager, or an `ExternalSecret` whose remote key is outside this
namespace's allowed prefixes and is being refused at admission by
[`policy/constraints/checkout-secret-paths.yaml`](policy/constraints/checkout-secret-paths.yaml).

**Action.** Today this cannot cause a checkout outage: the Rollout does not consume the Secret,
because Postgres is a stub. It is wired and unused, and that is in the README register. So treat it
as a ticket unless the operator's failure is a symptom of the IRSA rotation case — which is the one
worth escalating, because its only symptom is an operator failing to assume a role that no longer
exists, with nothing anywhere showing drift (the comment on `ignore_changes` in
[`tf/modules/gitops/main.tf`](tf/modules/gitops/main.tf) spells this out). `refreshInterval: 1h`, so
a fixed secret is picked up without anyone deploying.

### Node pressure

**Symptom.** Pods `Pending`, evictions, or a rollout that will not progress.

**Likely cause.** Most of this cluster's capacity is EKS Auto Mode, which scales on its own; the part
that does not is the small tainted managed platform pool that runs ArgoCD and the admission path —
`min_size = 3, max_size = 6` in production and `min_size = 1, max_size = 3` in staging
([`tf/main.tf`](tf/main.tf)). The checkout Rollout's zone spread is
`whenUnsatisfiable: DoNotSchedule`, required rather than preferred, so if a zone's capacity is
genuinely unavailable new pods stay `Pending` rather than packing into a surviving zone. That is the
deliberate direction: preferred scheduling silently packs every replica into one zone exactly when
capacity is tight, which is the moment the spread was supposed to help.

**Action.** Distinguish "Auto Mode has not scaled yet" (wait, and check NodePool events) from "the
platform pool is full", which is the serious one — the admission path must not depend on capacity
that only appears once admission succeeds, so a full platform pool can deadlock new scheduling. The
PDB allows `maxUnavailable: 1`, chosen over `minAvailable` because `minAvailable: 2` against
staging's 2 replicas would block every drain forever and therefore block cluster upgrades and Auto
Mode's consolidation ([`gitops/apps/checkout/base/pdb.yaml`](gitops/apps/checkout/base/pdb.yaml)).
Also note the staging-only correlated failure: one NAT gateway and no ECR VPC endpoints there, so a
NAT-zone failure stops new pods pulling images.

### A cluster-admin or identity-escalation event

**Symptom.** A notification from the account's security topic: `zenith-<env>-identity-escalation`,
`zenith-<env>-break-glass-used`, `zenith-<env>-detection-tampering`, or
`zenith-<env>-pause-switch-written` ([`tf/modules/detection/main.tf`](tf/modules/detection/main.tf)).

**Likely cause.** The identity rules fire on the escalation chain — `CreateRole`,
`AttachRolePolicy`, `PutRolePolicy`, `PutRolePermissionsBoundary`,
`DeleteRolePermissionsBoundary`, `CreatePolicyVersion`, `SetDefaultPolicyVersion`,
`UpdateAssumeRolePolicy`, `CreateUser`, `CreateAccessKey`, `CreateLoginProfile`,
`CreateSAMLProvider`, `UpdateOpenIDConnectProviderThumbprint`. A successful `CreateRole` is routine;
a successful `DeleteRolePermissionsBoundary` or `CreateAccessKey` **should not be possible** under the
permissions boundary, which is exactly why an event saying one happened is worth waking somebody for.
These rules live in us-east-1, because IAM and STS deliver their CloudTrail events there whatever
region the rest of the stack runs in.

**Action.** This is a security incident. Escalate; do not investigate alone, and do not assume it is a
false positive because the platform looks fine. Three things to establish, in order: who the
principal was (the trail is multi-region with log-file validation, into a bucket in a different stack
that the platform's own roles are denied every write and delete against by name), whether a
`cluster-admin` or `system:masters` binding was attempted — Gatekeeper refuses those cluster-wide,
whatever creates them
([`policy/constraints/cluster-admin-bindings.yaml`](policy/constraints/cluster-admin-bindings.yaml))
— and whether reconciliation needs stopping
([Break-glass](#break-glass-stopping-reconciliation)), remembering that `kubectl delete` alone does
not contain a manifest that is in Git. Note the honest limit of these alarms: detection here cannot
be switched off *quietly*, the history up to that moment is not editable by anybody in the account,
but a compromised pipeline **can** still switch it off loudly, and what it would have caught after
that moment is gone ([`tf/modules/detection/README.md`](tf/modules/detection/README.md)).

## Comms templates

Two of them, because this is a multi-tenant platform and the audiences are not the same. Impact in
**user terms**, never component terms: nobody outside the team knows or cares what ArgoCD is, and
"the application controller is unhealthy" tells a merchant nothing about whether they can take
payments.

Post the first update inside fifteen minutes even if the only honest content is "we are
investigating". An update that says little on time is worth more than a complete one that is late,
because silence is read as nobody looking.

### Platform-wide status update

```
[INVESTIGATING | IDENTIFIED | MONITORING | RESOLVED] — Checkout

Impact:        <what a customer cannot do, and roughly how many. e.g. "Around 1 in 5
               checkout attempts are failing with an error, across all merchants, since
               14:02 UTC." If some merchants are unaffected, say so.>
Not affected:  <what is still working. e.g. "Existing orders, refunds and the
               dashboard are unaffected.">
What we know:  <facts only, no speculation. e.g. "Errors began within two minutes of a
               deploy at 14:02 and are confined to one image version.">
What we are doing: <the current action, singular. e.g. "Rolling back to the previous
               known-good version; we expect to see recovery within five minutes.">
Next update:   <an absolute time, not "shortly". e.g. "15:10 UTC, sooner if anything
               changes.">
```

Four rules that make this work:

- **Impact before cause.** The reader wants to know whether they are affected before they want to
  know why.
- **One action at a time.** Listing three things being tried in parallel reads as panic, and usually
  is.
- **A named next-update time.** It is the only part of the message that reduces the number of people
  asking for an update, and it must be honoured even when there is nothing new to say.
- **No blame and no component names.** Write it as if the merchant's own engineers will read it,
  because they will.

### Merchant-specific update

For when one merchant's custom domain is affected and the platform is not — a situation
[step 6](#6-classify-bad-deploy-dependency-failure-or-edge-problem) specifically tells you to check
for. Sending the platform-outage message here does real damage: every other merchant reads it and
believes they are down.

```
[INVESTIGATING | IDENTIFIED | MONITORING | RESOLVED] — checkout.<merchant-domain>

Impact:        <scoped to them, explicitly. e.g. "Checkout on checkout.example.com has
               been returning errors since 14:02 UTC. Other merchants are not affected,
               and our platform-wide checkout API is healthy.">
What we know:  <e.g. "The certificate for your custom hostname has not completed
               validation." / "Requests for your domain are not reaching us.">
What we need from you, if anything: <be specific and bounded. e.g. "Your DNS still
               points <record> at <old target>; it needs to point at <new target>. We
               cannot change this from our side.">
What we are doing: <...>
Next update:   <absolute time>
```

That third field is the one that exists for this platform in particular. A merchant hostname can sit
`pending_validation` indefinitely because the merchant has not pointed DNS at us yet, and Terraform
surfaces that rather than waiting on it — because it cannot make somebody else change their DNS. When
that is the cause, the update is a request, not an apology, and saying so plainly resolves it faster.

## Backups

**The Postgres exists now**, in [`tf/modules/rds`](tf/modules/rds), and this section used to open by
saying it did not. The shape it describes is the shape that was built — `db.r6g.large` **Multi-AZ**
in production and `db.t4g.medium` single-AZ in staging, in the **isolated** subnet tier
([`tf/modules/vpc/main.tf`](tf/modules/vpc/main.tf): a route table with no NAT gateway and no
internet gateway at all), with **IAM database authentication** so the application holds no password,
and 14-day / 7-day backup retention.

Two qualifications, because "exists" is doing less work here than it looks:

- **Nothing has been applied.** The instance is planned, not created — `docs/plan/stag.plan.txt`
  shows it among 149 resources. So every number below is now traceable to a resource rather than to
  a register row, which is a real improvement, and still describes an instance nobody has restored.
- **The restore procedure has never been run**, and the section at the end of this document says so
  at more length. An unrehearsed restore is not a backup strategy.

What is genuinely still missing rather than merely unapplied: the **cross-account snapshot copy**,
called out in the table below as "should exist; does not". The dedicated CMK in `modules/rds` is
what makes it possible at all — a snapshot encrypted with `aws/rds` cannot be shared with another
account, because that key's policy cannot be edited — but no copy is configured.

### Frequency and retention

| | Production | Staging | Why |
| --- | --- | --- | --- |
| Automated snapshot | Daily, in a window outside merchant peak | Daily | The baseline, and on its own not sufficient — see PITR |
| PITR window | **14 days** | 7 days | Transaction logs, ~5-minute granularity. This is the one that matters |
| Manual / AWS Backup copy | Monthly, with its own retention | Not needed | Automated snapshots **die with the instance** |
| Cross-account copy | Should exist; does not | n/a | See the gap below |

**PITR is the control, not the daily snapshot.** A daily snapshot has an RPO of up to 24 hours. For a
checkout ledger that is not a number anyone would accept out loud, so quoting "we take daily backups"
as a backup strategy is the specific thing this table exists to prevent.

**Automated snapshots are deleted with the instance.** Delete the DB and they go with it, which means
the backup that survives an accidental or malicious instance deletion is a *manual* snapshot or an
AWS Backup copy. That is why the monthly copy is in the table rather than treated as optional.

### Where backups live, and who can delete them

The pattern this platform already applies to Terraform state is the right one here, for the same
reason, and it is worth copying rather than reinventing:

- `deletion_protection = true` and `skip_final_snapshot = false` on the instance, so "delete the
  database" is not one API call.
- Delete and retention-modify actions denied to every principal except the recovery identities — **as
  a resource policy wherever the service supports one**, not only on identities. The reasoning is
  spelled out in [`tf/s3_state/main.tf`](tf/s3_state/main.tf): an identity policy is only as good as
  the identity it is attached to, and the escalation this platform was open to was precisely
  "become a different identity in the same account". A resource policy has no such gap — it applies
  to a role created five minutes ago by a compromised pipeline exactly as it applies to the pipeline.
- An AWS Backup vault with **vault lock in governance mode**, which is the closest analogue to the
  state bucket's Object Lock, plus a restriction on who may use the bypass.

**The gap, named rather than hidden.** Backups in the same account as the database inherit that
account's blast radius: a compromised production account can erase the record of what production
contained. The equivalent gap for Terraform state is already in the README register ("State archive
outside the account": not implemented), and a database would inherit it unchanged. The answer is the
same — a copy in a different account, plus cross-region for region loss — and it is not built for
either.

### Encryption

Storage encrypted with a **customer-managed** KMS key, like Terraform state
([`tf/s3_state/main.tf`](tf/s3_state/main.tf)) and the cluster's Kubernetes-secret envelope
([`tf/modules/eks/main.tf`](tf/modules/eks/main.tf)). A CMK rather than the AWS-managed key
for the same two reasons as elsewhere: key-level audit, and the ability to revoke access without
touching the resource.

Snapshots inherit the key. The consequence people meet during a restore rather than before it: a
**cross-account copy needs the key shared with the destination account**, and a snapshot encrypted
with a key the destination cannot use is a snapshot that cannot be restored. That is one of the
things a rehearsal finds and a document does not.

### The restore procedure, including the step everybody skips

1. **Decide the target time and write it down.** For a PITR the input is a timestamp, and that
   timestamp is a decision about how much data you are choosing to lose. Make it deliberately, say it
   out loud to somebody, and put it in the incident channel.
2. **Pause deploys** — [`deploys_enabled`](#pausing-deploys). A pipeline shipping onto a database
   being restored is a second incident on top of the first one.
3. **Restore to a new instance. Never in place.**
   ```sh
   aws rds restore-db-instance-to-point-in-time \
     --source-db-instance-identifier zenith-main-checkout \
     --target-db-instance-identifier zenith-main-checkout-restore-<yyyymmdd-hhmm> \
     --restore-time <timestamp> \
     --db-subnet-group-name <the isolated-tier subnet group>
   ```
   A restore in place is not a restore; it is a second opportunity to lose the data, with the first
   copy gone.
4. **Verify the restore before cutting over. This is the step people skip.** AWS will tell you the
   restore *completed*, and that is not the question. Connect to the restored instance and check, at
   minimum:
   - row counts on the tables that matter, against what you expect for that timestamp;
   - the newest row's timestamp, against the target time you chose in step 1;
   - a read of one specific known record — a real order you can identify;
   - **the schema version.** A restore to a time before a migration gives you an older schema than
     the running code expects, and the code will discover that at its first query. This is the same
     coupling as in [Migrations](#migrations-why-rollback-is-not-enough), arriving from the other
     direction.

   "The restore completed" and "the data is there and the application can use it" are different
   claims, and only the second one ends an incident.
5. **Cut over by changing what the service connects to** — which on this platform is a GitOps change
   through a reviewed commit, not a hand edit, because `selfHeal: true` would revert a hand edit
   anyway.
6. **Then unpause deploys**, and not before.

### An unrehearsed restore is not a backup strategy

Everything above is a *claim* about what will happen the first time somebody tries it. The only thing
that turns a claim into a fact is having done it. Specifically, these are the claims nobody here has
tested: that the snapshot's KMS key is usable where the restore runs; that the isolated subnet group
still exists and the restored instance is reachable from the cluster; that the schema in the backup
matches an image we would want to run; and how long any of it takes.

The rehearsal is cheap and entirely specific: **once a quarter, restore production's latest PITR into
a throwaway instance in the staging account, run step 4 against it, and write down how long it
took.** Then the RTO is a measured number instead of a hope. Until that has been done at least once,
this section describes an intention, and the only honest RTO is "unknown".

## Disaster recovery

### What is multi-AZ here, and what is not

| Layer | Production | Staging | Source |
| --- | --- | --- | --- |
| EKS control plane | AWS-operated across zones | same | not ours to lose |
| Subnets | private `/20`, isolated `/24`, public `/24` — one of each in **every** zone the region offers | same | [`tf/modules/vpc/main.tf`](tf/modules/vpc/main.tf) |
| Platform node pool | `min_size = 3`, one per zone, `m6i.large` on demand | `min_size = 1`, `t3.large` burstable | [`tf/main.tf`](tf/main.tf) |
| Auto Mode capacity | AWS-operated, scales across the private subnets | same | [`tf/modules/eks/main.tf`](tf/modules/eks/main.tf) |
| Checkout pods | 6 replicas, `maxSkew: 1` on `topology.kubernetes.io/zone`, **`DoNotSchedule`** | 2 replicas, same constraint | [`rollout.yaml`](gitops/apps/checkout/base/rollout.yaml) |
| NAT egress | **one gateway per zone** | **one gateway, whole VPC** | [`tf/main.tf`](tf/main.tf) |
| ECR VPC endpoints | yes | **no** | [`tf/main.tf`](tf/main.tf) |
| ALB | public subnets, every zone | same | Auto Mode's controller, via the `kubernetes.io/role/elb` tag |
| Database | would be Multi-AZ | would be single-AZ | does not exist |
| Region | **one. Not multi-region, including state** | one | `zenith-tfstate-<account>-<region>` |

Three things in that table deserve to be read rather than skimmed:

**The zone spread is required, not preferred.** `whenUnsatisfiable: DoNotSchedule` means that if a
zone's capacity is genuinely unavailable, new pods stay `Pending` rather than landing in a surviving
zone. That is deliberate: preferred scheduling silently packs every replica into one zone exactly
when capacity is tight, which is precisely the moment the spread was supposed to help. The cost is
that during a capacity event you may see `Pending` pods and a correct configuration at the same time.

**Staging's single NAT gateway is the trade, and it is a correlated failure.** `single_nat_gateway =
local.env != "prod"`. It saves roughly 90 USD a month at three zones and makes every private subnet
in staging depend on one zone staying healthy. Because staging also has no ECR VPC endpoints, a
NAT-zone failure there stops new pods pulling images — so the failure arrives correlated, during the
zone event you are already handling. In an environment whose job is to be rebuilt, that is the right
trade. In the one that takes payments it is not, which is why production does not make it.

**Region loss is not covered and is not claimed to be.** Everything is in one region, state included.
The register already names cross-region replication of state as absent. Do not improvise a
multi-region story during an incident; the honest answer is that region loss is an extended outage.

### Cloudflare origin failover

**Not built.** Grep the repository: there is no `cloudflare_load_balancer`, no monitor and no origin
pool anywhere in it. What [`tf/modules/edge`](tf/modules/edge) creates is zone settings
(`ssl = "strict"`, HSTS, min TLS, authenticated origin pulls), two DNS records, the Cloudflare for
SaaS custom hostnames with their **fallback origin**, and four rulesets.

The fallback origin is easy to mistake for failover and is not it: it is a Cloudflare for SaaS
concept — where custom-hostname traffic goes — not a health-checked alternative target. And
`origin_hostname = null` on a first apply skips the origin records and the fallback origin entirely,
because the ALB does not exist until ArgoCD has reconciled the Ingress
([`tf/modules/edge/variables.tf`](tf/modules/edge/variables.tf)).

So today the edge has one origin, and when it is unhealthy Cloudflare serves its own error page. What
would have to be built, in this order:

1. **A second origin to fail over to.** There is none: one region, one cluster. Failover with one
   origin is a health check with nowhere to go, which is why this is step one and not step three.
2. **Resolve the shared-zone collision first.** `tf/main.tf` passes the *same* `zone_id` for
   production and staging, and a `kind = "zone"` ruleset is the single entrypoint for its phase — so
   whichever environment applies last owns the rules, and `ssl`, HSTS and `tls_client_auth` are
   zone-wide ([`tf/modules/edge/README.md`](tf/modules/edge/README.md), "One zone, two stacks — a
   collision this module cannot fix"). Adding a load balancer to a zone two states already contend
   over makes that worse, not better. The fix is a zone per environment, and it is a root change.
3. **A `cloudflare_load_balancer`** with a monitor on `/healthz` — which is unauthenticated and
   unthrottled on purpose, so it is already a legitimate monitor target — and two pools.
4. **A decision about what the second pool serves.** A static maintenance page from the merchant
   assets bucket is honest, cheap, and probably the right first version: a checkout API that fails
   fast with a clear 503 is better for a merchant than one that hangs.

Until then the honest statement is the short one: **there is no origin failover, and an origin outage
is a platform outage.**

### Terraform and ArgoCD state

**Where state lives.** One object per environment, in that environment's **own account** —
`s3://zenith-tfstate-<account>-<region>/platform/terraform.tfstate`
([`tf/envs/main/main.hcl`](tf/envs/main/main.hcl)) — encrypted with `alias/zenith-tfstate`,
versioned, with `use_lockfile = true` for S3-native locking and no `assume_role` anywhere, because
the exec role is already in the account that owns the bucket. The bucket is created by
[`tf/s3_state`](tf/s3_state), the one stack a human applies. The reasoning is
[decision 0004](docs/decisions/0004-state-in-each-account.md); the accepted cost is that an account's
blast radius now includes its own state.

**What protects it.** Versioning; Object Lock in **GOVERNANCE** mode with a 7-day default retention;
a lifecycle that expires superseded versions after 90 days but never below the 10 most recent, so a
quiet environment never ends up with one version and no history; and access logging into a separate
log bucket ([`tf/s3_state/main.tf`](tf/s3_state/main.tf)).

**Who can bypass GOVERNANCE.** GOVERNANCE is bypassable by design: a principal holding
`s3:BypassGovernanceRetention` deletes a locked version with one extra header. The bucket policy
therefore denies that action — plus `PutObjectRetention`, `PutObjectLegalHold` and
`PutBucketObjectLockConfiguration` — to every principal whose ARN is not in the recovery set
(`RestrictGovernanceBypassToRecoveryIdentities`). The recovery set is three entries: the **account
root user**, the **principal that applied the bootstrap**, and the **break-glass role**.

COMPLIANCE was considered and rejected with a reason worth knowing: it cannot be bypassed by anyone
including root, and also cannot be shortened or lifted — on a bucket the backend writes a new version
to on every single run, a wrong retention value would be unfixable storage whose only recovery path
is a new bucket and a migrated backend. GOVERNANCE plus a *resource-side* restriction gets the
practical guarantee while leaving the identities that are supposed to repair the account able to.

So the residual, stated exactly as the code states it: **the break-glass role and the root user can
still erase state history.** The alarm on break-glass use
(`zenith-<env>-break-glass-used`, [`tf/modules/detection/main.tf`](tf/modules/detection/main.tf)) is
what makes that visible rather than prevented. Those are not the same thing and nothing here pretends
otherwise.

**What rebuilding from Git recovers.** Every AWS resource `tf/` describes, the cluster, every add-on
at the exact chart version `charts/platform/values.yaml` pins, the Gatekeeper policies, the SLO
rules, and the workload at the digest the overlay names. That is the payoff of one stack with no root variables and of ArgoCD owning
the cluster from Git: the clone plus credentials for an account is the complete description.

**What rebuilding from Git does not recover:**

- **Data.** None today. When there is some, see [Backups](#backups-if-the-postgres-existed) — and
  note that a rebuild is precisely the moment an unrehearsed restore gets rehearsed, under the worst
  possible conditions.
- **Secret material.** Terraform creates empty **containers** only, by design, so no secret reaches
  state ([`tf/modules/secret`](tf/modules/secret)). The values were written out of band and are in
  Secrets Manager's recovery window — 30 days in prod, 7 in staging — or nowhere. A rebuilt platform
  has a `SecretStore`, an `ExternalSecret`, and nothing behind them.
- **The Cloudflare API token.** The one long-lived credential in a platform that otherwise holds
  none, because Cloudflare has no OIDC federation for API tokens. It is rotated by hand through the
  dashboard. Without it, `terraform apply` cannot configure the zone at all.
- **DNS and zone state beyond what Terraform owns.** `origin_hostname` is unknown on a first apply,
  so the origin records and the SaaS fallback origin are skipped and the first apply leaves the zone
  pointing nowhere. Merchant custom hostnames sit `pending_validation` until each merchant repoints
  their DNS, which no amount of Terraform can cause.
- **Object Lock itself.** `object_lock_enabled` must be set at bucket **creation** and cannot be
  added to an existing bucket. A state bucket rebuilt without it cannot be fixed in place.
- **CloudTrail history**, if that is what was lost. It is in a different stack and a different bucket
  for exactly this reason, fenced against every platform principal.
- **The meaning of `known-good.json`.** The file is in Git, so it survives. What does not survive is
  what it asserts: "this digest served production traffic successfully" is a claim about a cluster
  that no longer exists.

### The ordering of a from-scratch rebuild

Per account, and the order is not negotiable — each step exists because the one before it is a
precondition.

1. **`tf/s3_state`, by a human, with that account's credentials.** State bucket, KMS key, log bucket,
   the break-glass role, the CloudTrail evidence bucket and its key. Then move this stack's own state
   into the bucket it just created: `terraform init -migrate-state`. That is **the one legitimate
   `-migrate-state` in this repository** ([`tf/s3_state/README.md`](tf/s3_state/README.md)).
2. **`terraform output -raw backend_config`** and paste it into `tf/envs/<env>/main.hcl`.
3. **`terraform -chdir=tf init -reconfigure -lockfile=readonly -backend-config=envs/<env>/main.hcl`.**
   `-reconfigure` is mandatory. **Never `-migrate-state` or `-force-copy` here**: with one root and
   per-environment backend files they do not fix a mismatch, they copy one environment's state onto
   the other environment's key.
4. **Two-phase apply.** `terraform -chdir=tf apply -target=module.cluster`, then
   `terraform -chdir=tf apply`. Two phases because the Helm provider's host and CA come from the
   cluster module's outputs, which are unknown before the cluster exists.

   **This is the step that will stop you.** The Kubernetes API has no public endpoint by default
   ([`tf/modules/eks/variables.tf`](tf/modules/eks/variables.tf)), so the second apply
   cannot reach the cluster from a GitHub-hosted runner as this repository stands, and the two Helm
   releases fail. That is the module failing closed rather than inheriting `0.0.0.0/0`, and it means
   a from-scratch rebuild needs one of the access paths in
   [`tf/modules/eks/README.md`](tf/modules/eks/README.md) — an ephemeral in-VPC executor for
   the Helm stage is the preferred one — or the public endpoint enabled with a CIDR list as the
   documented interim. **It is the single largest unrehearsed step in this rebuild.**
5. **Let ArgoCD converge.** The root Application picks up `charts/platform` from Git and the sync
   waves run in order: namespaces with their Pod Security labels (−2), the controllers that own CRDs
   (−1), their configuration — constraints and verifiers (0), scanning and observability (1), the
   alert rules (2), the workloads (3). A wave only advances when the previous one is Healthy, so this
   ordering is real rather than a hint ([`charts/platform/values.yaml`](charts/platform/values.yaml)).
6. **Write the secret values back, out of band.** Nothing in the pipeline can do this and nothing in
   Git contains them.
7. **Close the origin loop.** Supply `origin_hostname` on a second apply, or hand the records to
   external-dns in-cluster, so the zone points at the new ALB. Until this, the platform is running
   and unreachable by name.
8. **Re-establish `known-good.json`** by deploying through `ci.yml` and letting a health gate pass.
   **Do not hand-write it.** It is the one input `scripts/rollback.sh` trusts, and a known-good digest
   nobody gated turns the rollback path into an unverified deploy.

**RTO and RPO: unknown.** Nothing in this sequence has been timed, because nothing in it has been
run. Naming an RTO that has never been measured is the one kind of claim this repository avoids, so
there is not one here. Measuring it is part of the game day below.

## Postmortem template

Blameless, and short enough that somebody will actually fill it in. Within two working days of
resolution, while people still remember the order things happened in.

```markdown
# <YYYY-MM-DD> — <one line, in user terms>

**Severity:** <...>   **Duration:** <first impact → recovery>   **Author:** <...>

## What customers experienced
<Two or three sentences. No component names. How many merchants, which
operations, how long.>

## Error budget consumed
<Against 99.9% monthly: what fraction of the month's budget this spent.
`checkout:error_ratio5m` over the incident window, or an estimate, said to be one.>

## Timeline (UTC)
| Time | Event |
| --- | --- |
| | first impact, as measured afterwards — often earlier than detection |
| | alert fired (name it) |
| | first human acknowledged |
| | cause identified |
| | mitigation applied (the command, so the next person can find it) |
| | recovery confirmed, and how it was confirmed |

## Contributing factors
<Plural, and conditions rather than culprits. "The gate measured the blend of
two revisions" is a contributing factor; "X deployed without checking" is not,
and is also not true — if one person's attention was the only thing between a
change and an outage, the system was the problem.>

## What made detection slow
<Its own heading because it is almost always the largest single win, and
because it is the one thing a postmortem reliably discovers that no design
review would. Gap between first impact and the alert; gap between the alert and
somebody looking; anything that was firing and ignored; anything that was
silent and should not have been — `CheckoutMetricsMissing` exists because of
this question.>

## What worked
<Keep it. Controls that fired correctly are the ones most easily deleted in
the next refactor because nobody wrote down that they helped.>

## Action items
| # | Action | Owner | By | Tracked as |
| --- | --- | --- | --- | --- |
| 1 | | | | |

<An action item with no owner and no date is a wish. Prefer two that will
happen to six that will not, and prefer changes to the system over changes to
how carefully people behave.>
```

## What has not been rehearsed

Stated plainly, because a runbook that overstates its own reliability is worse than no runbook — it
is read under pressure, by somebody who has no time to verify it.

- **Nothing in this document has been run against a live cluster.** There is no cluster here. Every
  command above was derived by reading the manifests, workflows and scripts in this repository, and
  each claim is cited so that it can be checked against the file rather than believed.
- **No game day has been run.** The rollback has never been exercised, the break-glass procedure has
  never been performed, and no restore has ever been attempted — because there is nothing to restore.
- **Several procedures need access that does not exist yet.** Every `kubectl` command here, the
  break-glass procedure included, needs an access path to a Kubernetes API that has no public
  endpoint. That path is documented in `tf/modules/eks/README.md` and not built.
- **Specific things that would be discovered in the first five minutes of a real incident:** whether
  the application controller is a StatefulSet or a Deployment in the chart version actually
  installed; whether the AnalysisTemplate's VictoriaMetrics address resolves; whether Cloudflare for
  SaaS traffic really arrives with the `origin-api.<zone>` Host that the overlays' tenancy
  configuration depends on; and how long any of this takes.

**The next thing to ship is a game day**, ahead of any further documentation. Not a tabletop — a
sequence of real actions in staging, each one timed and written down:

1. Deploy a deliberately broken digest to staging and let the canary analysis abort it. Confirm the
   pipeline's health gate fails on phase 3 rather than passing an aborted canary, and that the
   automatic rollback fires.
2. Run `scripts/rollback.sh stag "game day"` by hand, from a machine with nothing but `gh`
   installed. Time it from command to `/version` reporting the previous digest.
3. Flip `/zenith-stag/deploys_enabled` to `false`, confirm a deploy refuses at the `publish` job,
   then confirm a rollback still succeeds. That is the one claim in this runbook that would be most
   damaging to have wrong.
4. Scale `argocd-application-controller` to zero, delete a workload resource by hand, and confirm it
   stays deleted. Then scale back up and confirm it returns. Record which workload kind the chart
   actually ships.
5. Suspend `platform-root` and then one tenant Application, in that order, and confirm the single
   suspension sticks. Then try it in the wrong order and watch it revert, so that everyone has seen
   the failure mode once in a context where it does not matter.
6. Write down every command that did not work as written, and fix this document in the same pull
   request.

Until that has happened, treat this runbook as a well-researched first draft of the real one.
