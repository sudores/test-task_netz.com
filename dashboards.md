# Observability & SLOs

Two objectives, seven alerts, four dashboards, and an honest account of what none of it can see.

The authority for everything numeric in this document is
[`gitops/platform/observability/slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml). That
file is a `VMRule` the cluster evaluates; this one explains it, specifies the dashboards that read the
same series, and records where the design is weaker than the brief asks for. Where a number appears in
both, the rule file wins — a document that disagrees with the thing it documents is worse than no
document, because somebody will believe it during an incident.

Every PromQL expression below is either copied from that file or derived from the two metric families
[`app/main.go`](app/main.go) actually emits. Nothing here queries a metric or a label that does not
exist, and [How to verify a rule without a cluster](#how-to-verify-a-rule-without-a-cluster) says how
that claim can be checked without one — which is the position this repository is actually in.

> **Status.** Authored and rendered, never fired. No rule in this repository has been evaluated against
> a running VictoriaMetrics, no dashboard JSON exists, and no alert has ever routed anywhere. The
> [register rows](#register-rows) at the end state each gap in one line.

---

## Contents

- [The two objectives](#the-two-objectives)
- [What the service actually emits](#what-the-service-actually-emits)
- [How the series get collected](#how-the-series-get-collected)
- [The recording rules, and why every denominator is clamped](#the-recording-rules-and-why-every-denominator-is-clamped)
- [Alerts: the brief's three, and the six that exist](#alerts-the-briefs-three-and-the-six-that-exist)
  - [Why multi-window burn rates and not one threshold](#why-multi-window-burn-rates-and-not-one-threshold)
  - [The 5-minute threshold, and why 2% appears in three places](#the-5-minute-threshold-and-why-2-appears-in-three-places)
  - [The daily cost threshold lives in Terraform, not in a VMRule](#the-daily-cost-threshold-lives-in-terraform-not-in-a-vmrule)
  - [CheckoutLatencyP95High](#checkoutlatencyp95high)
  - [CheckoutMetricsMissing: the alert that protects the other five](#checkoutmetricsmissing-the-alert-that-protects-the-other-five)
  - [CheckoutDigestFailing, and revision-scoped analysis](#checkoutdigestfailing-and-revision-scoped-analysis)
- [The dashboards](#the-dashboards)
  - [1. Checkout SLO & error budget](#1-checkout-slo--error-budget)
  - [2. Checkout golden signals](#2-checkout-golden-signals)
  - [3. Deploy & canary, scoped by digest](#3-deploy--canary-scoped-by-digest)
  - [4. Platform & cost](#4-platform--cost)
- [The OTel / VictoriaMetrics / Grafana stub](#the-otel--victoriametrics--grafana-stub)
- [Sentry for app errors, and where the boundary sits](#sentry-for-app-errors-and-where-the-boundary-sits)
- [Defects found reading the rules](#defects-found-reading-the-rules)
- [What is not observable here](#what-is-not-observable-here)
- [How to verify a rule without a cluster](#how-to-verify-a-rule-without-a-cluster)
- [Register rows](#register-rows)

---

## The two objectives

### SLO1 — monthly checkout API availability ≥ 99.9%

0.1% of requests may fail in a calendar month. Expressed as time, that is **43 m 12 s** of total
outage in a 30-day month.

That translation is worth stating precisely, because it is where SLO arithmetic usually goes wrong.
The SLI here is a **request ratio**, not an uptime fraction:

```
availability = 1 - (5xx responses / all responses)
```

So "43 m 12 s" is a time-*equivalent*: it is the length of an outage that would consume the whole
budget **only** if traffic were uniform across the month and every request during the outage returned
5xx. A partial failure spends the budget more slowly and a traffic peak spends it faster. The
request-count form is the honest one: at a sustained 100 req/s the month is 259.2 M requests, and the
budget is **259 200 failed requests**.

Two further precisions:

- **30 days, not the calendar.** 43 m 12 s is 0.1% of 43 200 minutes. A 31-day month gives 44 m 38 s
  and February gives 40 m 19 s. The alerts below are all evaluated on *rolling* windows and never
  reset at a month boundary, which is deliberate: a budget that resets on the 1st invites spending the
  tail of it on the 30th, and a burn-rate alert that respects the reset is silent on the 31st for a
  rate that would be a page on the 2nd.
- **4xx is not an error.** A merchant posting a malformed body is the API working correctly, and
  counting it burns an error budget on somebody else's bug. Only `status="5xx"` is ours. This is stated
  in the rule file and it is the single most consequential choice in the SLI definition.

### SLO2 — P95 ≤ 300 ms on the checkout API path

The histogram in [`app/main.go`](app/main.go) is cut at
`0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.5, 1, 2.5, 5` seconds. The boundary at **exactly 0.3** is the
reason the objective is measurable rather than estimable, and the reason deserves to be spelled out
properly rather than left as "we picked good buckets".

`histogram_quantile` does linear interpolation *inside* whichever bucket contains the quantile. If the
nearest boundaries were 0.2 and 0.5, a P95 reported as 0.31 s would mean "somewhere between 200 ms and
500 ms, and we assumed the observations are spread evenly in there" — an assumption that is false for
request latency, which clusters. The objective would then be enforced against an artefact of the
interpolation, and whether a given five minutes passed or failed would depend on bucket geometry
rather than on the service.

With a boundary at 0.3 the *threshold test* becomes exact:

> `histogram_quantile(0.95, …) > 0.3` is true **if and only if** fewer than 95% of observations fell
> into buckets with `le ≤ 0.3`.

The reported *value* is still an interpolation inside whatever bucket it lands in — that is unavoidable
with histograms — but the pass/fail decision at the objective is a pure counting question, and
`CheckoutLatencyP95High` and the canary's `latency-p95` metric both test exactly that boundary. The
dashboards take the same point further: [panel 2.6](#2-checkout-golden-signals) states the latency SLI
as a ratio of bucket counts with no quantile function at all, which is the form that cannot be argued
with.

Two caveats carried honestly:

- **Measured at the service, not at the ingress.** The brief says "at the ingress". ALB target response
  time lives in CloudWatch, which nothing in this repository scrapes, so the histogram measures from
  the Go handler inwards and misses ALB queueing and TLS termination. Already in the README register;
  restated under [What is not observable here](#what-is-not-observable-here) with what it costs.
- **The `le` label is a string.** The exposition writes `strconv.FormatFloat(b, 'g', -1, 64)`, so the
  boundary is the literal `le="0.3"` — not `"0.30"`, and the 1-second bucket is `le="1"`, not `"1.0"`.
  `histogram_quantile` parses the label as a float and is unaffected; an explicit matcher is not. A
  panel written against `le="0.30"` returns no data and looks like an outage of the metric.

---

## What the service actually emits

Two metric families and nothing else, which is a design constraint rather than an accident: the
dependency graph of [`app/go.mod`](app/go.mod) is empty, so the `/metrics` endpoint is hand-written in
Prometheus text exposition format instead of using `client_golang`. Whatever is not in this table does
not exist, and a query that references it will return no data rather than an error.

| Series | Type | Labels on the series | Where each label comes from |
| --- | --- | --- | --- |
| `http_requests_total` | counter | `route`, `status`, `digest` | `route` and `status` from the request; `digest` from `IMAGE_DIGEST` |
| `http_request_duration_seconds_bucket` | histogram | `route`, `le` | `route` from the request; `le` from the bucket list |
| `http_request_duration_seconds_sum` | histogram | `route` | — |
| `http_request_duration_seconds_count` | histogram | `route` | — |

- **`route` is `r.Pattern`, never `r.URL.Path`.** The matched route is a bounded set — six entries
  across both listeners — and the path is not. Using the path is the standard way to take a metrics
  backend down with unbounded label cardinality, and it does not show up in staging. There is a test
  guarding it: `TestMetricsLabelsUseRoutePatternNotPath` in [`app/main_test.go`](app/main_test.go)
  fires three distinct unmatched paths and asserts none of them appears in the output and that all
  three collapse into the single series `route="unmatched"`.
- **`status` is a class**, `fmt.Sprintf("%dxx", code/100)` — so `2xx`, `4xx`, `5xx`. There is no
  `status="500"`, and `status=~"5.."` matches nothing. The SLI needs the class and nothing finer; the
  specific code is a question for logs and for Sentry, which is
  [the boundary this document draws later](#sentry-for-app-errors-and-where-the-boundary-sits).
- **`digest` carries the running image digest**, injected as `IMAGE_DIGEST` by the GitOps overlay's
  `configMapGenerator` — the same digest the overlay pins the image to, which is what makes the label
  trustworthy. An image cannot contain its own digest, so this is the only way the running process can
  name it. The label is emitted as a *fragment* (`,digest="…"`) substituted inside the brace list; it
  was once emitted after the closing brace, which made the line unparseable, which meant the counter
  silently did not exist in any environment where `IMAGE_DIGEST` was set — that is, every cluster. The
  unit tests did not catch it because `IMAGE_DIGEST` is unset under test, and the DAST job did not
  catch it because it grepped for the metric name. Both now assert the grammar
  (`TestMetricsExpositionIsParseable`, and the anchored `grep -qE` in
  [`.github/workflows/validate.yml`](.github/workflows/validate.yml)). Worth remembering when writing
  a panel: a metric name that parses is not a series that exists.
- **The histogram carries no `digest` and no `status`.** Deliberately. The latency aggregation is
  `sum by (le)`, which would sum a digest label away again, and the per-revision latency view the
  canary needs comes from the pod label instead (below). The counter carries `digest` only because two
  expressions group by it. Adding it to the histogram would multiply eleven series per route by a label
  that changes on every deploy, for no query that reads it.
- **Probes and scrapes are counted.** `instrument` wraps both muxes, so `GET /healthz`,
  `GET /readyz`, `GET /version` and `GET /metrics` all increment `http_requests_total`. This matters
  more than it looks and is the first entry under
  [Defects found reading the rules](#defects-found-reading-the-rules).
- **`/metrics` is on its own listener, port 9090.** Not a path on 8080. The Ingress backend names the
  `http` port, so nothing routes to 9090 from outside the cluster; a scrape target that names the
  running image digest and the whole route table is reconnaissance for anyone outside and of no use to
  a merchant. **Any dashboard, scrape config or runbook step written against `:8080/metrics` is wrong**
  — 8080 answers 404 for it, and the DAST job asserts that it does, because "we moved it" is not the
  same statement as "the old path is gone".
- **The metrics listener failing to bind is fatal to the pod**, by `os.Exit(1)`. The reasoning is the
  reasoning behind this whole document: a pod that serves traffic but cannot be scraped is invisible to
  the canary analysis, and an analysis that measures nothing approves everything. So the safe failure
  is no pod rather than an unmeasured one — exiting fails the startup probe and stops the rollout.
  Conversely the metrics listener is shut down **last** on SIGTERM, so the final scrape of a draining
  pod still reports the requests it served while draining: closing it first would hide exactly the
  window a rollout is judged on.

---

## How the series get collected

The scrape is [`gitops/apps/checkout/base/scrape.yaml`](gitops/apps/checkout/base/scrape.yaml), a
`VMServiceScrape` selecting `app.kubernetes.io/name: checkout` on the port **named** `metrics` — the
name, not the number, because both Services expose 9090 under that name and a number would need
changing in two places.

Two things about it are load-bearing for everything below.

**The scrape adds labels the process never emits.** `namespace`, `pod`, `service`, `container`,
`endpoint`, `job` and `instance` come from the operator's relabeling, not from `app/main.go`. This is
why every rule in `slo-rules.yaml` can say `namespace="checkout"` even though no line of Go writes a
`namespace` label. Anyone auditing a query against the service's source alone will conclude the label
does not exist; it does, one layer up.

**`podTargetLabels: [rollouts-pod-template-hash]` is what makes revision-scoped analysis possible.**
It copies that pod label onto every series scraped from the pod, as `rollouts_pod_template_hash` —
dashes become underscores, which is the kind of detail that costs an afternoon if you query the dashed
form. Argo Rollouts sets the label per ReplicaSet, so during a canary two values are present at once
and a query can name one of them.

Without that line, every query returns the **blended** rate of old and new. A canary analysis measuring
the blend approves a broken deploy as long as the stable version is healthy enough to drag the average
down — and the healthier the service normally is, the more effectively it hides its own canary. With
3 replicas and one canary pod, a canary failing 100% of its requests shows up as a 33% aggregate error
rate; with 10 replicas and one canary, 10%. The analysis would reject both, but for the wrong reason
and at the wrong threshold, and at 20 replicas it would reject neither. The pod label turns "is the
canary the thing that is broken" from an inference into a query, which is the whole argument of
[dashboard 3](#3-deploy--canary-scoped-by-digest).

The canary analysis itself —
[`gitops/apps/checkout/base/analysistemplate.yaml`](gitops/apps/checkout/base/analysistemplate.yaml) —
queries VictoriaMetrics directly at
`http://vmsingle-observability.observability.svc.cluster.local:8429`. That address is derived from the
Helm release name (`observability`, which is the ArgoCD Application name) and is **unverified against a
running cluster**. If it is wrong, every `AnalysisRun` errors rather than silently passing, which is the
right failure direction and is why there is no fallback — but it is the first thing to check on a first
install, and it is in the README register.

---

## The recording rules, and why every denominator is clamped

Seven recording rules, in group `checkout.sli` at a 30 s interval. The alerts are expressed against
these rather than against raw counters for two reasons that are really one reason: the ratio is
computed once instead of in six places where the six could disagree, and a dashboard and an alert that
read the same series cannot tell you different things about the same minute. That is the most expensive
kind of confusion during an incident — the graph says 0.8% and the page says 2.3% and the next twenty
minutes go on reconciling them instead of on the outage.

| Rule | What it is for |
| --- | --- |
| `checkout:request_rate5m` | the denominator, and the thing `absent()` watches |
| `checkout:error_ratio5m` | the 5-minute threshold alert, and the short window of the fast burn |
| `checkout:error_ratio30m` | the short window of the slow burn |
| `checkout:error_ratio1h` | the long window of the fast burn |
| `checkout:error_ratio6h` | the long window of the slow burn |
| `checkout:latency_p95_5m` | SLO2, route-scoped to `POST /api/checkout` |
| `checkout:error_ratio5m_by_digest` | attribution — which image is failing |

**Every denominator is wrapped in `clamp_min(…, 1e-9)`.** Without it, an idle window gives
`0 / 0`, which in PromQL is `NaN`, and `NaN` compares **false against every threshold**. The alert does
not fire. It does not fire *loudly* either — there is no error, no gap in the graph, no indication that
the comparison was meaningless. A division by zero in an SLI is an alert that silently never fires, and
the inverse mistake is just as bad: an alert that *does* fire whenever traffic stops is an alert people
turn off, and then it is not there when it matters.

So the clamp is the small, boring version of the right behaviour: `0 / 1e-9 = 0`, a quiet window reads
as zero errors, and the "no traffic at all" case is handled by a separate alert
([`CheckoutMetricsMissing`](#checkoutmetricsmissing-the-alert-that-protects-the-other-five)) whose
severity and runbook are appropriate to it.

Two things the clamp does **not** do, both worth knowing before trusting a panel:

- It does not rescue an **absent** denominator. `clamp_min` of an empty vector is an empty vector, so if
  the series disappear entirely the division yields nothing rather than zero. That case is `absent()`'s
  job, not the clamp's.
- It does not bound a **tiny** denominator. One request in five minutes is a rate of 0.0033, which is far
  above `1e-9`, so the clamp never engages and a single 5xx reads as a 100% error ratio. See
  [Defects found reading the rules](#defects-found-reading-the-rules) — `CheckoutDigestFailing` guards
  against exactly this with a minimum-traffic conjunction, and the aggregate alerts do not.

---

## Alerts: the brief's three, and the six that exist

The brief asks for three alert rules: SLO burn, a 5-minute error rate above 2%, and a daily cost
threshold. The repository has six, in two systems. Mapping rather than pretending the brief's list is
the whole set:

| The brief asks for | What implements it | Where it lives |
| --- | --- | --- |
| SLO burn | `CheckoutErrorBudgetBurningFast` (14.4×, page) + `CheckoutErrorBudgetBurningSlow` (6×, ticket) | `slo-rules.yaml` |
| 5-minute error rate > 2% | `CheckoutErrorRateHigh` | `slo-rules.yaml` |
| daily cost threshold | `aws_budgets_budget.daily` → SNS | [`tf/modules/guardrails/main.tf`](tf/modules/guardrails/main.tf) |
| — | `CheckoutLatencyP95High` (SLO2 has to be enforced too) | `slo-rules.yaml` |
| — | `CheckoutMetricsMissing` (the one that makes the rest trustworthy) | `slo-rules.yaml` |
| — | `CheckoutDigestFailing` (a promoted digest failing after the canary approved it) | `slo-rules.yaml` |

Severities are `page` for everything except the slow burn, which is a `ticket`. There is no third tier
and nothing is routed by team, because there is one service and one on-call rotation; see
[`ON-CALL.md`](ON-CALL.md).

> **Nothing is routed anywhere yet.** This repository configures no Alertmanager receiver, route or
> inhibition rule — [`charts/platform/values.yaml`](charts/platform/values.yaml) enables the chart's
> Alertmanager and says nothing further about it. So `severity: page` currently pages nobody, and what
> happens to a firing alert is whatever the chart's default configuration does with it. The labels are
> the contract a route will match on; the route does not exist. Register row below.

### Why multi-window burn rates and not one threshold

A single "error rate above X for Y minutes" alert on a 99.9% objective has to choose, and either choice
is wrong.

Set X near the budget's own rate — 0.1% — and it fires constantly. A single 5xx out of a thousand
requests is 0.1%, which is *exactly on budget*, i.e. completely normal. The alert is now a background
noise generator, and the predictable end of that is a silenced alert and a Slack channel nobody reads.

Set X high enough to be quiet — say 5% — and a 1% error rate never pages at all. 1% is ten times the
budget: it exhausts the month in three days. Nothing is on fire, no graph looks alarming, and the
objective is gone by Thursday. This is the failure a static threshold is structurally incapable of
catching, because the thing that makes it dangerous is its *duration*, and a threshold has no opinion
about duration beyond its `for:` clause.

**Burn rate** removes the choice by normalising against the budget. A burn rate of 1 consumes the
monthly budget in exactly a month. 14.4 consumes it in 30/14.4 ≈ **2.1 days**. 6 consumes it in
**5 days**. So instead of asking "is the error rate high", the alert asks "at this rate, how long until
there is no budget left" — which is the question somebody actually wants woken up for.

The two multipliers are not arbitrary. They are the pairs from the Google SRE workbook, chosen so that
each alert fires after a fixed *fraction of the budget* has been spent:

| Alert | Long window | Short window | Threshold | Budget consumed when it fires | Of 43 m 12 s |
| --- | --- | --- | --- | --- | --- |
| `CheckoutErrorBudgetBurningFast` | 1 h | 5 m | 14.4 × 0.001 = **1.44%** errors | 2% in one hour | ≈ 52 s |
| `CheckoutErrorBudgetBurningSlow` | 6 h | 30 m | 6 × 0.001 = **0.6%** errors | 5% in six hours | ≈ 2 m 10 s |

The fast one catches **a short total outage**: at 100% errors, 14.4× is reached inside the 1-hour window
in a couple of minutes, and the alert's `for: 2m` means a genuine hard failure pages in roughly four
minutes having spent about 1.5% of the month. The slow one catches **a steady bleed**: 0.6% errors is
invisible on a graph, survives a deploy review, and consumes the month in five days. It is a `ticket`
rather than a page precisely because it has been true for hours and will still be true in the morning —
and because paging someone at 03:00 for a condition that needs a code change, not a restart, is how a
rotation stops trusting its pager.

**The short-window conjunction is the part that is easy to leave out.** Both alerts are an `and` of a
long window and a short one:

```promql
checkout:error_ratio1h > (14.4 * 0.001)
  and
checkout:error_ratio5m > (14.4 * 0.001)
```

The long window gives the alert its *meaning* — it is the one that says the budget is genuinely being
spent — but it also gives it a one-hour memory. Without the short window, a five-minute outage at
100% errors leaves the 1-hour ratio above 1.44% for the rest of the hour, so the alert keeps paging for
fifty-five minutes about an incident that ended. Somebody is then debugging a resolved outage, or, more
likely, learning that this alert's pages do not correspond to live problems.

The short window is a liveness condition: *it is still happening now*. It adds no sensitivity — a
condition that only ever narrows the firing set cannot — and it is what makes the alert resolve
promptly when the cause does. The windows are the standard 1/12 ratio of the long one (1 h → 5 m,
6 h → 30 m), short enough to resolve quickly and long enough not to flap on a single scrape interval.

**What this pair still does not do** is page on a *small* total outage. If a single tenant's traffic is
3% of the whole and every one of its requests fails, the aggregate error ratio is 3% — which does trip
`CheckoutErrorRateHigh`. If that tenant is 0.4% of traffic, nothing fires, ever, and that tenant is
completely down. The aggregate SLO is structurally blind to it, and the honest fix is per-tenant SLOs,
which this platform cannot compute because `merchant_id` is deliberately not a metric label. See
[What is not observable here](#what-is-not-observable-here).

### The 5-minute threshold, and why 2% appears in three places

`CheckoutErrorRateHigh` is `checkout:error_ratio5m > 0.02` for 5 m, at `severity: page`. It is kept as
its own rule rather than folded into the burn rates above, and the reason is not redundancy — it is
that **2% is a number three independent systems enforce**, and the alert is one of the three:

| Where | The expression | What it measures |
| --- | --- | --- |
| the canary's `AnalysisTemplate` | `failureCondition: isNaN(result[0]) \|\| result[0] > 0.02` | 5xx ratio for **one revision**, 1-minute rate, five samples 30 s apart, `failureLimit: 0` |
| `CheckoutErrorRateHigh` | `checkout:error_ratio5m > 0.02` | 5xx ratio for the **whole namespace**, 5-minute rate |
| [`scripts/healthgate.sh`](scripts/healthgate.sh) | `[ "${error_percent}" -gt "${max_error_percent}" ]`, called with `2` from [`deploy.yml`](.github/workflows/deploy.yml) | failed `curl /healthz` from a **GitHub runner over the public hostname**, 300 s in staging, 600 s in production |

**The consequence, stated plainly: a deploy that would page somebody cannot pass a promotion gate.**
The threshold that wakes a human and the threshold that lets a digest through are the same number, in
three places, by construction — not because somebody remembered to keep them aligned. If 2% is wrong,
it is wrong everywhere at once and the change is one grep.

Two precisions, because "the same number" is a weaker claim than it sounds:

- **They measure different things.** The analysis sees one revision from inside the cluster; the alert
  sees the whole namespace; the gate sees `/healthz` from outside, through Cloudflare and the ALB, and
  cannot distinguish the canary from the stable version. Agreement on the number is not agreement on
  the measurement, and they will disagree about reality in the ordinary case where only the canary is
  broken — which is exactly why there are three and not one. The analysis is the fast, authoritative
  path; the gate is the slower black-box second opinion that decides whether *promotion* continues.
- **The gate's threshold was not 2% until this document was written, and the fix is worth knowing
  about.** It still uses integer arithmetic on purpose — the only floating-point tool guaranteed to be
  present is `awk`, and a gate should not depend on more than it has to — but it used to compare a
  *floored percentage*: `failed * 100 / total`. At staging's ≈150 probes, 4 failures floored to 2 and
  passed while 5 floored to 3 and failed, so the real tripping point was 3.3% there and about 3% in
  production. A gate whose effective limit depends on the sample size is not the limit anybody agreed
  to, and it is the specific failure this "same number in three places" claim exists to prevent. The
  comparison is now cross-multiplied — `failed * 100 > total * max_error_percent` — which is exact at
  2% for any sample size, and the floored percentage survives only in the log line.

  The direction of the old error was permissive, and what kept that from mattering is that the gate is
  not the thing protecting the canary: the `AnalysisTemplate`, which has no rounding and
  `failureLimit: 0`, aborts first. Worth stating plainly rather than leaving as reassurance — a
  second opinion that silently disagrees with the first by a third is not a second opinion.

The alert's own `for: 5m` on a 5-minute rate means roughly ten minutes from onset to page, by which
time Argo Rollouts has long since aborted an in-flight canary. That is intended: this alert's real job
is the case where **no deploy is in flight** and the error rate rose on its own — a dependency, a
certificate, a traffic shape. The description says so, and points at
[`scripts/rollback.sh`](scripts/rollback.sh) for the case where it was a deploy after all.

### The daily cost threshold lives in Terraform, not in a VMRule

The third alert the brief asks for is not in `slo-rules.yaml`, and
[`gitops/platform/observability/kustomization.yaml`](gitops/platform/observability/kustomization.yaml)
says so in a comment rather than leaving a reviewer to notice.

**Billing data is not a cluster metric.** Cost lives in Cost Explorer, on AWS's own ingestion delay, in
units nothing in the cluster can compute: a NAT gateway's hourly charge, an ALB's LCU-hours, Auto Mode's
per-instance management fee, S3 request charges, the KMS key that encrypts the alert topic. A VMRule
that alerted on spend would first require getting cost data *into* VictoriaMetrics — a CUR export, a
parser, a pipeline, and a second scraped system — in order to re-derive an alert AWS already sends for
free. Worse, it would make the cost alarm depend on the cluster being healthy, and "the cluster is on
fire" and "the cluster is expensive" are correlated events.

So the mechanism is Terraform's, in [`tf/modules/guardrails`](tf/modules/guardrails/main.tf):

| Piece | Value |
| --- | --- |
| Budget | `aws_budgets_budget.daily`, `time_unit = DAILY` |
| Limit | **$250/day** production, **$60/day** staging — `local.daily_budget_usd` in [`tf/main.tf`](tf/main.tf) |
| First notification | `FORECASTED` above **80%** (`budget_alert_at_percent`) — warns before the money is spent |
| Second notification | `ACTUAL` above **100%** — the one that justifies pausing deploys |
| Destination | SNS topic `<name>-cost-alerts`, plus any `budget_subscriber_emails` |
| Encryption | a **customer-managed** KMS key, `alias/<name>-alerts` |
| The action it prompts | SSM parameter `/<name>/deploys_enabled`; `deploy.yml` refuses to promote when it reads `false` |

**Daily, not monthly**, because a monthly budget tells you about a runaway on the 28th. A daily one
tells you tomorrow morning, which is the difference between a surprise and an incident.

Two details in that module are worth repeating here because they are the kind of thing that makes a
cost alert look configured and not be:

- **Budgets publishes to SNS directly**; there is no EventBridge rule in this path. EventBridge is in
  [`tf/modules/detection`](tf/modules/detection/main.tf), which raises security findings onto its own
  topic and shares the same KMS key — which is why `events.amazonaws.com` appears in that key's policy
  alongside `budgets.amazonaws.com`. If you are looking for the cost alert's wiring, it is two
  resources and a topic policy, not a rule bus.
- **The key is customer-managed because `alias/aws/sns` fails silently here.** Server-side encryption on
  an SNS topic requires the *publisher* to hold `kms:GenerateDataKey*` and `kms:Decrypt`, and for an AWS
  service publisher that grant can only come from the key policy — which cannot be edited on an
  AWS-managed key. A topic encrypted with `alias/aws/sns` therefore accepts publishes from IAM
  principals and rejects them from services: nothing errors during apply, the console shows an
  encrypted and correctly configured topic, and the cost alerts simply never arrive. That is a dollar a
  month to avoid, and it is the most expensive silent failure in the cost path.

The dollar reasoning, what drives the number and what to do when it trips, is
[`COST_NOTES.md`](COST_NOTES.md). This document's only claim on it is the one above: the third alert
exists, it is not a VMRule, and that is deliberate.

### CheckoutLatencyP95High

`checkout:latency_p95_5m > 0.3` for 10 m, `severity: page`, `slo: latency`. Not in the brief's list of
three, and omitting it would mean SLO2 was a number in a document rather than something the cluster
enforces — which is the distinction this whole file exists to make.

`for: 10m` is longer than the availability alert's because latency is noisier and a slow ten minutes is
not an outage. The threshold is the objective exactly, not a looser number, for the reason given under
[SLO2](#slo2--p95--300-ms-on-the-checkout-api-path): at a bucket boundary, "exactly the objective" is a
free and exact test, so there is nothing to buy by loosening it.

One behaviour to know before trusting the panel: `checkout:latency_p95_5m` is **NaN** when no
`POST /api/checkout` request happened in the window, because every bucket rate is zero and
`histogram_quantile` of an all-zero histogram is undefined. `NaN > 0.3` is false, so the alert stays
quiet on an idle service — the right direction — but a Grafana panel will show a gap, and a gap in a
latency graph is indistinguishable from a gap in the scrape. [Panel 1.7](#1-checkout-slo--error-budget)
exists to tell those two apart.

### CheckoutMetricsMissing: the alert that protects the other five

```promql
absent(checkout:request_rate5m)
```

`for: 10m`, `severity: page`. This is the most important rule in the file and the one most likely to be
cut as an afterthought.

**Every other alert divides by a request rate.** If the scrape target disappears — a broken selector, a
renamed label, a crash-looping pod, a `VMServiceScrape` pointed at the `http` port instead of `metrics`
— the numerator and the denominator vanish together, every ratio becomes an empty vector, and all five
threshold alerts go permanently quiet. Silence then means "healthy" and "blind" at the same time, and
nothing in the system distinguishes them. The dashboard does not help: it is merely *empty*, which on a
service that is sometimes idle looks like a quiet afternoon. **This is the failure mode that hides every
other failure**, and it is the one where the cost of being wrong compounds — you are not only down, you
are down and unable to tell.

So one rule asserts the existence of the thing the others assume, and its `description` says the quiet
part out loud: *until this is fixed, every other checkout alert is silent for the wrong reason*.

The scrape config is written with the same thought. The `VMServiceScrape` names the Service port
`metrics` rather than a number, and the file explains what pointing it at `http` would cost: 8080
answers 404 for `/metrics`, so the scrape **succeeds**, returns nothing, and every SLI series is simply
absent. The canary analysis then has nothing to query, which its `isNaN` conditions turn into a failed
rollout rather than a passed one — safe, but the symptom is "every deploy is rejected", which is a long
way from the cause.

The same reasoning is why **the metrics listener failing to bind is fatal to the pod**. A pod serving
traffic that cannot be scraped is invisible to the canary analysis, and an analysis that measures
nothing approves everything. Given the choice between no pod and an unmeasured pod, the manifest picks
no pod: `os.Exit(1)` fails the startup probe and the rollout stops. That is the same decision as
`isNaN(result[0])` being a failure condition rather than a pass, and as `absent()` being an alert — the
platform refuses, in three independent places, to treat the absence of a measurement as a good
measurement.

Two things it still does not cover, said here rather than discovered later:

- **It cannot fire if vmalert is down.** A rule only evaluates while the thing evaluating it is alive.
  The layer below this file is the chart's own `defaultRules: create: true`, which ships alerts for the
  VictoriaMetrics components themselves. The protector has a protector; the chain ends at Alertmanager,
  and this repository has not configured a dead-man's-switch route — register row below.
- **It cannot fire while the probes keep the series alive.** `absent()` tests existence, not value. A
  service whose merchant traffic has been black-holed at the edge still answers kubelet probes and
  scrapes, so `checkout:request_rate5m` remains a healthy-looking few requests per second and nothing
  fires. This is the most serious gap in the current rules and it is the first
  [known weakness](#defects-found-reading-the-rules).

### CheckoutDigestFailing, and revision-scoped analysis

```promql
checkout:error_ratio5m_by_digest > 0.05
  and on (digest) (sum by (digest) (rate(http_requests_total{namespace="checkout"}[5m])) > 0.2)
```

`for: 5m`, `severity: page`. Argo Rollouts aborts a canary on its own `AnalysisTemplate`, which is the
fast path and the one that matters. This alert covers the case **after** that: a digest the analysis
already finished and approved, now failing in production — which is precisely the case nobody is
watching for, because the deploy is over and the pipeline reported success.

What the `digest` label buys is **attribution as a query rather than an inference**. During and after a
rollout several digests can be serving. An aggregate error ratio tells you something is wrong; it does
not tell you *which image*, and the gap between those two is where somebody starts rolling back by
timestamp and guesswork. Grouping by digest makes the alert's own summary name the artefact —
`Image {{ $labels.digest }} is failing more than 5% of requests` — and the digest is exactly the
identifier [`scripts/rollback.sh`](scripts/rollback.sh) takes, the one `/version` reports, and the one
the overlay pins. One identifier, end to end, so "roll back to what" is not a judgement call.

The `and on (digest)` conjunction is a **minimum-traffic guard**: more than 0.2 req/s on that digest.
Without it, one failed request on a digest that is nearly idle — a terminating pod, a canary at the
first weight step — is a 100% error ratio and a page. The guard is the thing the aggregate burn alerts
lack, and that asymmetry is the second
[known weakness](#defects-found-reading-the-rules).

The complementary axis is `rollouts_pod_template_hash`, and the two are not interchangeable:

| | `digest` | `rollouts_pod_template_hash` |
| --- | --- | --- |
| Set by | the process, from `IMAGE_DIGEST` | the scrape, from the pod label |
| On | `http_requests_total` only | every series from the pod, histogram included |
| Identifies | the **artefact** — what to roll back to | the **ReplicaSet** — what the canary is |
| Survives | a rollout, a restart, a rollback | only while that ReplicaSet exists |

So latency per revision is only answerable through the pod label, because the histogram carries no
digest; and "which image do I deploy instead" is only answerable through the digest, because a
pod-template hash is not a thing you can `docker pull`. Dashboard 3 uses both, each for the question it
can actually answer.

---

## The dashboards

Four dashboards, specified as panels with queries. Not a screenshot wishlist: a panel without a query
is a request for somebody else to invent an SLI, and the whole point of the recording rules is that the
SLI is defined once.

Two rules apply throughout.

**Prefer a recording rule over re-deriving it.** Where a panel can read `checkout:error_ratio5m`, it
does, instead of re-writing the division. There is then exactly **one** definition of "error ratio" in
the system, so the graph and the page cannot disagree about the same minute; re-deriving it in a panel
creates a second definition that will drift the first time the rule changes — and it will drift
silently, because both expressions still return numbers. The two places below that deviate say why they
deviate.

**Absolute rates need de-duplication; ratios do not.** The `VMServiceScrape` selects on
`app.kubernetes.io/name: checkout`, which matches **both** the `checkout` and `checkout-canary`
Services, and both expose the `metrics` port. In steady state Argo Rollouts points both at the same
ReplicaSet, so every pod is scraped twice, producing two series per route that differ only in the
`service` label. `sum(rate(...))` therefore reads **2×** the true request rate. Ratios and quantiles are
unaffected — numerator and denominator double together, and `sum by (le)` scales all buckets uniformly —
which is a quiet argument in favour of the recording rules being ratios. But a traffic panel is not a
ratio, and during a rollout the duplication disappears (each Service then selects a different
ReplicaSet), so an un-de-duplicated rate graph **halves when a deploy starts and doubles when it
finishes**. That artefact looks exactly like a traffic event. The de-duplicated form is
`max by (pod, …)` before the outer `sum`, and it is used wherever an absolute rate is displayed.

> **Nothing below is provisioned.** No dashboard JSON and no `grafana_dashboard` ConfigMap exists in
> this repository. The chart sets `grafana.defaultDashboardsEnabled: true`, so Grafana arrives with the
> upstream Kubernetes and VictoriaMetrics dashboards and a datasource pointed at `vmsingle`; these four
> are ours and they are a specification. Register row below.

### 1. Checkout SLO & error budget

The dashboard a page links to. One screen that answers "are we meeting the objectives, and how much
budget is left".

**1.1 — Availability, last 5 minutes** (stat, percent, 3 decimals)

```promql
1 - checkout:error_ratio5m
```

**1.2 — Error ratio across all four windows** (timeseries, log scale, percent)

```promql
checkout:error_ratio5m
checkout:error_ratio30m
checkout:error_ratio1h
checkout:error_ratio6h
```

Four series, one panel, with threshold lines at `0.001` (on budget), `0.006` (the 6× alert),
`0.0144` (the 14.4× alert) and `0.02` (the 5-minute alert). This single panel is the picture of every
availability alert in the file: you can see which window crossed which line and therefore which alert
is about to fire, or why one fired and another did not. Log scale, because the interesting range spans
0.01% to 100% and a linear axis renders the entire budget as a flat line on the floor.

**1.3 — Burn rate, in multiples of the budget** (timeseries, thresholds at 6 and 14.4)

```promql
checkout:error_ratio1h / 0.001
checkout:error_ratio6h / 0.001
```

The same data as 1.2 in the unit the alerts actually reason in. A reading of 1 means "spending the
budget at exactly the rate the month allows"; 14.4 means "the month is gone in two days". Arithmetic on
a recording rule, so still one definition of error ratio.

**1.4 — Budget remaining, 30-day rolling** (stat, percent, red below 25%)

```promql
1 - (
  sum(increase(http_requests_total{namespace="checkout",status="5xx"}[30d]))
    /
  clamp_min(sum(increase(http_requests_total{namespace="checkout"}[30d])), 1)
) / 0.001
```

The one panel that cannot read a recording rule, because no rule records a 30-day window — and one
should not: a 30-day range on a 30 s evaluation interval is an expensive query to run every half
minute, and nothing alerts on it.

Three honest caveats on this number:

- **The clamp constant is `1` here, not `1e-9`**, and the difference is deliberate. `increase()` returns
  a request *count*, not a rate, so clamping to `1e-9` would make a single 5xx in an otherwise empty
  month read as a burn of a billion. Clamping to one request bounds the worst reading at 100%.
- **Rolling, not calendar.** It answers "what did the last 30 days cost", which is the question during
  an incident. The objective is stated per calendar month, so this figure and a month-end report will
  not match, and neither is wrong.
- **It is exactly at the edge of retention.** `vmsingle.spec.retentionPeriod` is `30d`, so a `[30d]`
  lookback reaches the oldest sample that exists and the far end of the window is continuously being
  dropped. `increase()` extrapolates over gaps, so early in a cluster's life this panel reads
  optimistically. A 90-day retention, or a recorded daily budget-spend series, is what makes it
  trustworthy.

**1.5 — Days of budget left at the current rate** (stat, capped display)

```promql
(30 * 0.001) / clamp_min(checkout:error_ratio1h, 1e-9)
```

Budget-days = 30 / burn-rate. Healthy service, enormous number — cap the panel at 30 and read it as
"fine". The value of the panel is the shape as it falls.

**1.6 — P95 against the objective** (timeseries, threshold line at 0.3, unit seconds)

```promql
checkout:latency_p95_5m
```

**1.7 — Is the SLI reporting at all** (stat, red when non-zero)

```promql
absent(checkout:request_rate5m)
```

The alert, as a panel, deliberately on the SLO dashboard rather than a platform one. It is what
distinguishes "no errors" from "no data", which is the distinction every other panel here silently
assumes somebody has already made. Paired with the raw rate so the blind case and the idle case look
different:

```promql
checkout:request_rate5m
```

Read that second series knowing it is **2× the real rate in steady state** (see above) and that it
includes probe and scrape traffic — about 3.2 req/s of floor in production with six replicas, 1.1 in
staging with two. It is a liveness indicator, not a traffic graph; panel 2.1 is the traffic graph.

### 2. Checkout golden signals

Traffic, errors, latency, saturation, for the service as a whole. The dashboard you open when the SLO
dashboard says something is wrong and you want to know what.

**2.1 — Traffic by route** (timeseries, req/s, stacked)

```promql
sum by (route) (
  max by (pod, route, status) (rate(http_requests_total{namespace="checkout"}[5m]))
)
```

De-duplicated, for the reason given above. The `max by (pod, route, status)` collapses the two scrapes
of each pod; the outer `sum by (route)` is the graph. Stacked, so the probe routes are visible as the
constant floor they are rather than mixed into the business traffic — which is the whole point of
looking at this per route.

**2.2 — 5xx rate by route** (timeseries, req/s)

```promql
sum by (route) (rate(http_requests_total{namespace="checkout",status="5xx"}[5m]))
```

Absolute errors, not a ratio — a count is what tells you how many merchants were affected. Not
de-duplicated on purpose: this panel is read for shape and attribution, the doubling is uniform, and
adding the `max by` wrapper to every panel obscures the ones where it matters.

**2.3 — Status-class mix** (timeseries, req/s, stacked)

```promql
sum by (status) (rate(http_requests_total{namespace="checkout"}[5m]))
```

Three series at most: `2xx`, `4xx`, `5xx`. The `4xx` line is here precisely because it is **not** in the
SLO: a 4xx spike is a merchant's integration breaking, or a client sending a body the validator now
rejects, and it is invisible in every availability panel by design. Seeing it next to 5xx is how a
deploy that changed the validation rules gets noticed before the support tickets.

**2.4 — Error ratio** (timeseries, percent)

```promql
checkout:error_ratio5m
```

The recording rule, not a re-derivation. Same series as the alert, same series as panel 1.2.

**2.5 — Latency quantiles on the checkout path** (timeseries, seconds, threshold at 0.3)

```promql
histogram_quantile(0.50, sum by (le) (rate(http_request_duration_seconds_bucket{namespace="checkout",route="POST /api/checkout"}[5m])))
checkout:latency_p95_5m
histogram_quantile(0.99, sum by (le) (rate(http_request_duration_seconds_bucket{namespace="checkout",route="POST /api/checkout"}[5m])))
```

P95 reads the recording rule; P50 and P99 are derived here because no rule records them and nothing
alerts on them. The `sum by (le)` aggregation and the `route` matcher are copied from the rule verbatim
so the three lines are the same measurement at three quantiles.

**2.6 — Fraction of checkout requests inside the objective** (timeseries, percent, threshold at 0.95)

```promql
sum(rate(http_request_duration_seconds_bucket{namespace="checkout",route="POST /api/checkout",le="0.3"}[5m]))
  /
clamp_min(sum(rate(http_request_duration_seconds_count{namespace="checkout",route="POST /api/checkout"}[5m])), 1e-9)
```

The latency SLI with **no quantile function at all** — a ratio of two bucket counts, which exists only
because 0.3 is a real boundary. This is the panel that settles an argument about whether the objective
was met: it is a count of requests that finished inside 300 ms over a count of requests, and there is
nothing in it to interpolate. Below 0.95 means the P95 objective is being missed, exactly and by
definition.

`_count` is used as the denominator; `le="+Inf"` is the same number. `le="0.3"` must be written exactly
that way — see the note under [SLO2](#slo2--p95--300-ms-on-the-checkout-api-path).

**2.7 — Unmatched routes** (timeseries, req/s)

```promql
sum(rate(http_requests_total{namespace="checkout",route="unmatched"}[5m]))
```

Everything the route table did not match, collapsed into one series by `instrument` (`route = "unmatched"`
when `r.Pattern` is empty). A rising line is a client calling a path that no longer exists, or somebody
enumerating the API surface. It is also the panel that proves the cardinality guard is working: if this
is ever broken into many series, the label is carrying paths and the backend is in trouble.

**2.8 — Saturation: CPU throttling** (timeseries, seconds/s)

```promql
rate(container_cpu_cfs_throttled_seconds_total{namespace="checkout",container="checkout"}[5m])
```

**Not from the service.** This comes from the kubelet/cAdvisor scrape that the
`victoria-metrics-k8s-stack` chart configures, and it is the one panel here whose series this repository
does not define — flagged because an audit of these queries against `app/main.go` will not find it, and
because it is unverified like everything else. It belongs on this dashboard because CPU throttling shows
up directly in the P95 the SLO is measured against: the Rollout gives CPU headroom (requests `100m`,
limit `1`) precisely so that throttling a checkout handler is not the explanation for a latency alert.

The honest gap: **the service exposes no saturation metric of its own.** No in-flight gauge, no queue
depth, no connection-pool stats (there is no pool — Postgres is a stub). The one that would earn its
place is `http_requests_in_flight`, which is the metric that distinguishes "slow" from "overloaded", and
it is three lines of Go on top of the existing `metrics` struct.

### 3. Deploy & canary, scoped by digest

The dashboard that answers **"is the canary the thing that is broken"** as a query rather than an
inference. Open it during a rollout and after a `CheckoutDigestFailing` page.

**3.1 — Traffic share by digest** (timeseries, percent, stacked to 100%)

```promql
sum by (digest) (rate(http_requests_total{namespace="checkout"}[5m]))
  /
scalar(clamp_min(sum(rate(http_requests_total{namespace="checkout"}[5m])), 1e-9))
```

Which images are serving, and in what proportion. During a canary this is the panel that shows whether
the weight steps are doing what the Rollout claims: weights are implemented by **replica count**, not by
a traffic router, so a `setWeight: 20` with six replicas is one pod — about 17%, not 20 — and in staging
with two replicas the first step is 50%. This panel shows the real number instead of the requested one.
After a rollout it should settle to a single digest at 100%; a second digest lingering means a pod did
not get replaced.

**3.2 — Error ratio by digest** (timeseries, percent, threshold at 0.05)

```promql
checkout:error_ratio5m_by_digest
```

The recording rule the alert fires on, at the alert's threshold. One caveat that will otherwise read as
a broken panel: **a digest with no 5xx at all produces no series.** The rule's numerator is
`sum by (digest) (rate(…status="5xx"…))`, which has no series for a digest that has not failed, so the
division drops it. "No data" is the healthy reading. For a dashboard that is the wrong default — a panel
must distinguish *zero* from *unknown*, even though an alert must not fire on *unknown* — so this is the
one panel that deviates from the recording rule, with a zero fill:

```promql
(
  sum by (digest) (rate(http_requests_total{namespace="checkout",status="5xx"}[5m]))
    or
  sum by (digest) (rate(http_requests_total{namespace="checkout"}[5m]) * 0)
)
  /
clamp_min(sum by (digest) (rate(http_requests_total{namespace="checkout"}[5m])), 1e-9)
```

`rate(…) * 0` keeps the label set and contributes zero, so `or` fills in every digest the left side is
missing. Use the recording rule as the primary series and this as a second, hidden-by-default query, or
accept the gaps — but do not quietly replace the rule with this expression, because then there are two
definitions of error-ratio-by-digest and the alert reads the other one. The cleaner fix is in
`slo-rules.yaml`, and it is in [Defects found reading the rules](#defects-found-reading-the-rules).

**3.3 — Error ratio by revision** (timeseries, percent, threshold at 0.02)

```promql
sum by (rollouts_pod_template_hash) (rate(http_requests_total{namespace="checkout",status="5xx"}[5m]))
  /
clamp_min(sum by (rollouts_pod_template_hash) (rate(http_requests_total{namespace="checkout"}[5m])), 1e-9)
```

**This is the canary analysis's own query, un-templated.** The `AnalysisTemplate` runs it with
`rollouts_pod_template_hash` pinned to one value and a 1-minute rate; this panel runs it grouped, over
five minutes, for every revision at once. That is the difference between the machine's view and a
human's: the analysis needs one number to decide, and a human needs to see the stable version next to
the canary to know whether the canary is *worse* or whether everything is bad. The threshold line is the
analysis's 2%, so you can see what the `AnalysisRun` saw and why it did or did not abort.

The 1-minute window and `failureLimit: 0` in the template are not reproducible on a dashboard and should
not be: a panel that flickers red on one bad scrape teaches people to ignore it, while an analysis that
tolerates one bad measurement serves the second thirty seconds of errors to real merchants to confirm
the first.

**3.4 — P95 by revision** (timeseries, seconds, threshold at 0.3)

```promql
histogram_quantile(
  0.95,
  sum by (le, rollouts_pod_template_hash) (rate(http_request_duration_seconds_bucket{namespace="checkout",route="POST /api/checkout"}[5m]))
)
```

Per-revision latency, which is **only** possible because of `podTargetLabels`. The histogram carries no
`digest`, so there is no digest-scoped equivalent of this panel and there cannot be one without adding a
label that multiplies eleven series per route on every deploy. This is the concrete payoff of that one
line in the scrape config: a canary that is correct but twice as slow is caught here, and in the
`latency-p95` metric of the analysis, and nowhere else.

**3.5 — Traffic per revision** (timeseries, req/s)

```promql
sum by (rollouts_pod_template_hash) (rate(http_requests_total{namespace="checkout"}[1m]))
```

The analysis's third metric, `receiving-traffic`, with its `>= 0.1` req/s floor. It exists because the
other two are a ratio and a quantile, and on a canary receiving no traffic both are NaN — which the
`isNaN` conditions already treat as a failure, but with a message that sends somebody to read the
application logs when the actual fault is a Service selector or a scrape config. This panel says what is
wrong: nothing is reaching the new pods.

**3.6 — Scrape health** (table / timeseries)

```promql
up{namespace="checkout"}
```

```promql
count by (rollouts_pod_template_hash) (max by (pod, rollouts_pod_template_hash) (up{namespace="checkout"}))
```

`up` is synthesised per target and carries the relabeled target labels, `rollouts_pod_template_hash`
included, so the second query is pods-per-revision — the replica-count view of what `setWeight` actually
did. The first is the cause layer beneath `CheckoutMetricsMissing`: that alert says the SLI stopped, this
says which target stopped producing it. Note that each pod appears twice (two Services), which is what
the `max by (pod, …)` is for; two targets down for one pod is one pod.

### 4. Platform & cost

The honest framing first: **the dollar numbers are not in this cluster and will not be.** AWS Budgets
owns the threshold and the notification, for the reasons under
[the cost alert](#the-daily-cost-threshold-lives-in-terraform-not-in-a-vmrule). What a cluster dashboard
can show is the *drivers* — the things that move spend, early enough to act — plus a text panel stating
where the actual alert lives so nobody looks for a cost graph that does not exist.

The chart ships Grafana dashboards for VictoriaMetrics' own health and for Kubernetes
(`defaultDashboardsEnabled: true`), so this dashboard does not restate node CPU or TSDB ingestion rate.
The queries below come from the chart's bundled `kube-state-metrics` and are, like everything else here,
unverified against a running cluster — flagged for the same reason as panel 2.8.

**4.1 — Namespace quota headroom** (bar gauge, percent)

```promql
kube_resourcequota{namespace="checkout",resource="requests.cpu",type="used"}
  / on (namespace, resource)
kube_resourcequota{namespace="checkout",resource="requests.cpu",type="hard"}
```

Repeat for `requests.memory`, `limits.cpu`, `limits.memory` and `pods`. The `on (namespace, resource)`
matcher is required, not decoration: the two sides differ only in the `type` label, and a default match
finds nothing.

This is the cost panel that actually bites before the bill does. The `ResourceQuota` in
[`gitops/platform/namespaces/limits.yaml`](gitops/platform/namespaces/limits.yaml) is what stops a bad
replica count or a canary that never finishes — two full-size ReplicaSets running indefinitely — and it
is sized to fit the stable set plus a canary at 100%, because a quota that refuses a normal rollout
halfway through is a worse failure than the one it guards against. Headroom approaching zero during a
rollout means the quota is about to become the outage.

**4.2 — Replicas against the pod ceiling** (stat, `40` as the max)

```promql
count(max by (pod) (up{namespace="checkout"}))
```

**4.3 — Nodes** (stat)

```promql
count(kube_node_info)
```

Auto Mode scales this, and it is the single largest line in the bill after the NAT gateways. A step
change here with no corresponding traffic change on
[dashboard 2](#2-checkout-golden-signals) is the signature of something requesting capacity it does not
need.

**4.4 — Where the cost alert actually is** (text panel, no query)

> Daily AWS Budget — **$250/day** production, **$60/day** staging. `FORECASTED` notification at 80%,
> `ACTUAL` at 100%, both to SNS `<name>-cost-alerts`.
> [`tf/modules/guardrails/main.tf`](tf/modules/guardrails/main.tf) · reasoning in
> [`COST_NOTES.md`](COST_NOTES.md).
> The action it prompts is the SSM parameter `/<name>/deploys_enabled`; `deploy.yml` refuses to promote
> when it reads `false`.

A text panel rather than a graph, because the alternative is a plausible-looking cost chart built from
cluster metrics that does not reconcile with the invoice — and a cost number that disagrees with the
bill is worse than no cost number.

**4.5 — The deploy pause switch** — *not observable from the cluster.* Its state is an SSM parameter the
pipeline reads; nothing in Kubernetes can see it, and nothing in this repository exports it. During a
cost incident the question "are deploys currently paused" is answered with
`aws ssm get-parameter --name /zenith-<env>/deploys_enabled`. A small exporter, or a CI job writing the
value to a metric, would put it on this dashboard; neither exists.

---

## The OTel / VictoriaMetrics / Grafana stub

The brief asks for a stub. Here is exactly where the line between built and stubbed falls, component by
component, because "we have observability" is a claim that is usually a stub wearing a chart version.

### What exists

| Component | State | Where |
| --- | --- | --- |
| VictoriaMetrics single-node | **declared**, `victoria-metrics-k8s-stack` chart pinned `0.99.1`, 30-day retention | [`charts/platform/values.yaml`](charts/platform/values.yaml) |
| vmagent (scraping) | **declared**, same chart | same |
| vmalert (rule evaluation) | **declared**, same chart | same |
| Alertmanager | **declared**, same chart; **no receiver, route or inhibition rule configured anywhere** | same |
| Grafana | **declared**, `defaultDashboardsEnabled: true`, datasource auto-provisioned by the chart | same |
| Upstream Kubernetes/VM alert rules | **declared**, `defaultRules: create: true` | same |
| Our SLO rules | **written**, 8 recording rules + 7 alerts | [`slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml) |
| Our scrape config | **written**, `VMServiceScrape` with `podTargetLabels` | [`scrape.yaml`](gitops/apps/checkout/base/scrape.yaml) |
| Our dashboards | **specified in this document**; no JSON, no provisioning ConfigMap | here |
| OTel collector | **declared**, `opentelemetry-collector` chart pinned `0.183.2`, DaemonSet, contrib image, `logsCollection` + `kubernetesAttributes` presets. There is now an explicit `config:` block, and its exporter is `debug` — so it still collects and discards, but the discarding is **named in the values file** rather than inherited from a default | [`charts/platform/values.yaml`](charts/platform/values.yaml) |
| Log destination | **absent** — the pipeline exists, the backend does not | — |
| OTel instrumentation in the service | **absent** | — |
| Traces | **absent** — no span is ever created anywhere | — |
| Sentry | **absent** — no SDK, no DSN, no mention in the repository | — |

"Declared" means an ArgoCD `Application` exists in the platform chart at a pinned version and has never
been synced, because nothing in this repository has been applied to a cluster. The whole stack is one
chart rather than four on purpose: storage, scraping, rule evaluation, routing and dashboards are
components that only work as a set, so they are versioned and upgraded as a set.

### Be precise about the OTel part

**A collector is deployed. There is no OpenTelemetry in this platform.** Both halves of that are true,
and the gap between them is the stub — but the gap is not the one it first looks like. It is worth being
exact, because "no collector" and "logs are collected" are both wrong and the truth is more interesting
than either.

**What is installed.** [`charts/platform/values.yaml`](charts/platform/values.yaml) declares an
`opentelemetry-collector` Application at **version 0.183.2**, in namespace `observability` at sync
wave 1, `mode: daemonset`, image `otel/opentelemetry-collector-contrib`, with
`presets.kubernetesAttributes.enabled: true` and `presets.logsCollection.enabled: true`. The
`logsCollection` preset adds a `filelog` receiver over the node's container log directory and wires it
into a logs pipeline; `kubernetesAttributes` enriches each record with pod, namespace and container
metadata. So a real log pipeline exists, on every node, and it works.

**What is missing is a destination.** The chart now carries an explicit `config:` block with a `debug`
exporter and a one-exporter logs pipeline, which is the same shape the preset would have built by
default — so container logs are still read off every node, enriched, and then **discarded**. What
changed is only that the discarding is declared: `debug` with no verbosity writes a count rather than
the records, and a reader of `values.yaml` can see there is no backend instead of having to know what
the chart's default exporter does.

**That is worse than having no collector at all**, and the reason is a defect class this repository keeps
catching in its own comments, arriving here in infrastructure form: *it reads as working.* The DaemonSet
is `Running`. The ArgoCD Application is `Healthy`. The `observability` namespace carries a deliberate
Pod Security exception — `baseline` rather than `restricted`, because the collector needs a `hostPath`
to read container logs, and
[`gitops/platform/namespaces/namespaces.yaml`](gitops/platform/namespaces/namespaces.yaml) says so
explicitly — which is documentary evidence that somebody thought about this component and decided it was
worth a relaxation. Nothing is broken enough to alert, nothing is absent enough to notice, and the first
person to go looking for yesterday's logs finds out. A component that is visibly present and silently
inert is the most expensive kind of gap, because it stops anybody else from finding it.

**The service has no OTel SDK**, which is the other half and is accurate. [`app/go.mod`](app/go.mod) has
no `require` block and no `go.sum` — the dependency graph is empty by design — so there is no `otelhttp`
handler, no `TracerProvider`, no OTLP exporter and no context propagation. The string `traceparent` does
not appear anywhere in this repository. Nothing emits a trace, so the collector receives none: its
traces and metrics pipelines have no producers even before the question of an exporter arises. Adopting
the SDK is what would buy the trace across **edge → ingress → service → Postgres**, which is the thing
this platform most lacks — and is the subject of the next section.

**Scheduling, and where the stated reasoning stops holding.** The collector is deliberately *not* pinned
to the tainted platform node pool. The grounds are stated in the chart next to `trivy-operator`: an
add-on whose absence is not an outage does not get the protected capacity, which Auto Mode's burstable
capacity covers instead. That is a sound argument for metrics and scanning. It is considerably weaker for
logs, because the moment you most want a node's logs is the moment something evicted the thing that was
reading them — and a log collector that loses its place during the event it was meant to record has the
same problem as the discarded-logs case, one layer along.

**What an exporter alone would still not buy.** Two things belong in the same change, not a later one:

- **`file_storage` plus a `sending_queue`.** Without a persistent queue, a collector restart loses
  whatever it had buffered — again, precisely during the incident. The durability argument for running an
  aggregator at all is only partly bought by an exporter; it is finished by an extension that survives
  the pod.
- **A retention and redaction policy at the collector.** On a checkout path, redaction belongs at the
  aggregation point rather than at each emitter: a `transform` or `redaction` processor is one place to
  enforce it, auditable in one file, and it still applies to a log line somebody adds next quarter
  without thinking. The service's own logging is careful today — `writeJSON` responses, shape-checked
  fields, no bodies — but "careful by convention at every call site" is not a control, and the
  tenant-mismatch line that logs two merchants' identifiers
  ([see the Sentry section](#sentry-for-app-errors-and-where-the-boundary-sits)) is the example that
  already exists.

**What would ship next,** in order: an `exporter` and an explicit `pipelines` block; a backend — and
**VictoriaLogs** is the obvious one, since the VictoriaMetrics stack is already installed in this same
namespace, shares Grafana, and its chart repository is already in the AppProject's `sourceRepos`, so
adding it needs no change to the trust boundary; `file_storage` and a `sending_queue`; a retention period
and a redaction processor. Until all four exist, the honest description is the one at the top of this
section: a log pipeline with no destination.

### What adopting OTel would change

The thing this platform most lacks is **a trace across the whole request path**, and that is precisely
what metrics cannot be made to give. Today a 400 ms P95 is a number with no decomposition: there is no
way to tell ALB queueing from TLS termination from handler time from the database call that does not
exist yet. The hop-by-hop story:

| Hop | What it would take | What it buys |
| --- | --- | --- |
| Cloudflare → origin | a Worker or transform rule injecting `traceparent`; Cloudflare does not emit W3C trace context on its own | edge time, cache status and WAF decisions on the same timeline as the handler |
| ALB → pod | the ALB propagates `X-Amzn-Trace-Id`, not `traceparent`, so the first real span starts in Go unless the edge injects one | the queueing and TLS time that SLO2 currently misses |
| the handler | `go.opentelemetry.io/otel` + `otelhttp` middleware, replacing `instrument` | per-request attribution, and spans for validation vs. tenant resolution vs. work |
| → Postgres | `otelsql` around the driver, once there is a database | the slow-query attribution that is the usual explanation for a latency SLO miss |
| collector | a real `config` with an OTLP receiver and an exporter, probably gateway mode alongside the DaemonSet, with tail-based sampling | somewhere for the spans to go |
| storage | a trace backend — Tempo, Jaeger — with its own retention and cost | the ability to open the trace behind a Sentry issue |

**What it costs, stated rather than waved at:**

- **The empty dependency graph goes away.** `go.opentelemetry.io/otel` plus `otelhttp` plus gRPC brings
  tens of transitive modules into an artefact this platform signs, scans and promises to have verified.
  That is the single strongest supply-chain statement the service currently makes, and it would be
  traded for tracing. It is a defensible trade — tracing a payment path is worth real money — but it is a
  trade, not an upgrade, and `go.sum`, Trivy's surface, the cosign SBOM and the Ratify verification all
  grow with it.
- **Cardinality and volume.** Spans are per-request; metrics are per-route. Sampling becomes a design
  decision rather than a default, and an unsampled checkout path at real volume is the largest data
  source this platform would own.
- **A second storage system,** unless the metrics path is reused. VictoriaMetrics has an OTLP ingestion
  endpoint, so the collector could write metrics into the existing store rather than standing up a second
  TSDB — confirm the endpoint for the pinned chart version before relying on it. Traces need their own
  store regardless.
- **The PSA relaxation becomes justified** instead of being paid for nothing, which is the one line in
  the current state that improves.

What adopting OTel would **not** change: the SLO rules. They would keep reading
`http_requests_total` and `http_request_duration_seconds_bucket`, whether those are emitted by hand or by
the OTel Prometheus exporter, because the SLI definition is a property of the objective and not of the
instrumentation. That is worth keeping true through the migration — swapping the exporter and the SLI in
one change means no window where the old and new numbers can be compared.

### Grafana, concretely

What ships next is small and specific: one `ConfigMap` per dashboard in
`gitops/platform/observability/`, labelled `grafana_dashboard: "1"` so the chart's sidecar picks it up,
holding the JSON for the four dashboards above. The queries are in this document so that the JSON is a
transcription rather than an invention — and so that a reviewer can check the queries without reading
dashboard JSON, which nobody does.

Deliberately **not** `grafana.dashboards` values in the chart: a dashboard is content, it changes far
more often than the platform does, and putting it in the chart means a chart release per panel tweak.

---

## Sentry for app errors, and where the boundary sits

**There is no Sentry integration today.** No SDK (the dependency graph is empty), no DSN, and no mention
of Sentry anywhere in this repository. What follows is the design, and the constraints it would have to
honour on a checkout path, because the constraints are the interesting part.

### The boundary

Metrics and error tracking answer different questions, and conflating them produces either an
unaffordable metrics backend or a useless one:

| | Metrics (VictoriaMetrics) | Error tracking (Sentry) |
| --- | --- | --- |
| Answers | **how many**, **how fast**, for how long, which route, which digest | **which line**, **which request**, what the inputs were, how often this exact fault |
| Shape | low-cardinality aggregates over bounded label sets | high-cardinality individual events, grouped by fingerprint |
| Drives | SLOs, burn-rate alerts, canary analysis, promotion gates | the fix |
| Retention | 30 days of series | weeks of events, with quotas |
| Costs | cardinality | volume and PII exposure |

`checkout:error_ratio5m` can tell you 2.3% of requests are failing and that it started four minutes ago
on digest `sha256:…`. It cannot tell you it is a nil-map write in tenant resolution reached by a specific
request shape. Putting `merchant_id` on a metric to find out would be the cardinality mistake the
`r.Pattern` test exists to prevent, one label over.

### What would send to it

- **Panics, via a `recover()` in `instrument`** — and this closes a real gap, not just a reporting one.
  Today `instrument` calls `next.ServeHTTP`, then computes elapsed time and calls `observe()`. A panic in
  a handler unwinds past all of that: `net/http` recovers at the connection level, logs, and closes the
  connection. **That used to mean a panicking request was recorded nowhere at all** — no 5xx, no latency observation, not
  even a count. The error budget does not move, the burn alerts stay quiet, and the only trace is a
  stack in the container log and a 502 the ALB generates in CloudWatch, which nothing here scrapes. One
  `defer` that recovers, reports to Sentry, observes a `5xx`, and writes a 500 fixes the metric, the
  SLO and the error report in the same three lines. It is the first thing to do with an SDK and it is
  worth doing without one.
- **5xx responses the handler writes deliberately** — none exist yet, because every failure path in
  `checkout` is a 4xx or a 403, but the Postgres call that is a `time.Sleep` today will produce them.
- **Startup misconfiguration.** `newTenancy` drops malformed `TENANT_HOSTS` entries with a `warn` and
  carries on — correct behaviour (refusing to start would take checkout down for every merchant because
  of a typo in one row) and currently visible only in a container log nothing aggregates. One merchant's
  host silently unserved, which is a 403 on every checkout for that merchant, is exactly the event that
  should arrive as an issue.
- **Not** the tenant-mismatch 403. It is a client error by design, it is high-volume if anyone starts
  probing, and sending it would make the error tracker a traffic log. At most a breadcrumb.

Set `release` to the **image digest** — the same `IMAGE_DIGEST` the overlay injects, the same string the
`digest` metric label carries, the same string `/version` reports and `rollback.sh` takes. Then Sentry's
"first seen in release" lines up with `checkout:error_ratio5m_by_digest`, and "which deploy introduced
this" is a lookup rather than a correlation exercise.

### What must never be in an event payload

This is a checkout path in a multi-tenant platform, so the rules are not stylistic:

- **No card data.** No PAN, no CVV, no expiry, under any circumstances. The service's request shape today
  is `merchant_id`, `amount_cents`, `currency` and nothing else — it never sees an instrument — and that
  bound is worth keeping deliberately rather than by luck. The moment a payment field exists, an error
  tracker that captures request bodies is a PCI finding.
- **No tokens or credentials.** Not the `Authorization` header, not cookies, not the database credential
  the `ExternalSecret` will populate, not the service account's projected JWT, not an IRSA session.
  Concretely: no `sendDefaultHeaders`, an explicit header denylist, and `beforeSend` scrubbing by key
  name rather than by value pattern.
- **No request bodies.** `maxRequestBodySize: "never"`. The body is up to 64 KiB of merchant-controlled
  JSON, which means it is the one field an attacker can choose the contents of, and the destination is a
  third-party system a support engineer reads.
- **Never another tenant's `merchant_id`.** This one is specific and already latent in the code: the
  tenant-mismatch branch logs `host_merchant` **and** `claimed_merchant` — two merchants' identifiers in
  one record. That is correct for a local log and wrong for a shared error-tracking project, where it
  means one tenant's identifier is visible in an issue another tenant's incident produced. The options
  are to drop that event (preferred — it is a 4xx), to send the bound merchant only, or to send a
  salted hash. A project per tenant does not scale and should not be proposed.
- **No client IP.** `sendDefaultPii: false`, which also keeps Sentry from inferring a user from the
  connection. The `Host` header is not PII but it *is* tenant-identifying, so it is a tag, not free text.

### The sampling and PII trade

- **Do not client-sample errors.** A `sampleRate` below 1 drops events uniformly, which means it can drop
  the only event that explains an incident — and incidents are exactly when the rate spikes and the
  sampler bites hardest. Control volume with server-side rate limiting and good fingerprinting
  (one issue with 40 000 events is cheap; 40 000 issues is not) rather than by discarding evidence.
- **Do sample traces heavily** if tracing arrives: `tracesSampleRate` of 0.01–0.05 with tail-based
  sampling in a gateway collector, biased to keep errors and slow requests. A full trace of every
  checkout is the largest and least useful data set this platform could produce.
- **The real trade is not volume, it is scrubbing.** Every field removed to protect a tenant is a field
  missing when somebody debugs at 03:00. The resolution is to scrub by **default-deny** — an explicit
  allowlist of tags (`route`, `status`, `digest`, bound merchant, `POD_NAME`) and nothing else — and
  then to add fields deliberately, with a reason, rather than to start from everything and remove what
  somebody notices. A denylist on a payment path is a list of the leaks somebody thought of.

### What it would take to wire it

Small, and it has a natural home. The DSN is a secret, and the `SecretStore`/`ExternalSecret` pair in
both overlays is **already wired and currently populates a Secret nothing mounts** (a register row in the
README: the service reads no secret yet, because Postgres is a stub). A Sentry DSN would be its first
real consumer, which also exercises the secrets path before a database depends on it. Against that: the
SDK breaks the empty dependency graph, and Sentry is a third-party egress destination from a service
that has no `NetworkPolicy` and, in staging, one NAT gateway. Both belong in
[`SECURITY.md`](SECURITY.md) rather than here.

---

## Defects found reading the rules

Nobody has read these expressions against a running series database. What follows is the result of
reading them closely against [`app/main.go`](app/main.go) and the scrape config, in severity order.

**Two of them were fixed in the same change that added this document**, and they are written up as
found-and-fixed rather than quietly deleted: the defect is the interesting part, and the second one is
the reason they had to move together. The rest are open and recorded, because
[`slo-rules.yaml`](gitops/platform/observability/slo-rules.yaml) is the authority and this document
does not get to quietly disagree with it.

### 1. The availability SLI was not route-scoped — fixed

`checkout:error_ratio5m` and its three siblings divided 5xx by **all** requests in the namespace, and
`instrument` wraps both muxes — so the denominator included `GET /healthz`, `GET /readyz`,
`GET /version` and `GET /metrics`. The latency rule **was** already route-scoped to
`POST /api/checkout`, with a comment about not being diluted by the probes, which is what made the
asymmetry look unintended rather than considered.

The floor is quantifiable. Per pod: liveness every 10 s (0.1/s), readiness every 5 s (0.2/s), the ALB
health check every 10 s (0.1/s), and the scrape every 15 s against two Services (0.13/s) — about
0.53 req/s, all `2xx`. Six replicas in production is **≈3.2 req/s of permanent, always-successful
traffic**; staging's two replicas give ≈1.1. So a total failure of `POST /api/checkout` read as roughly
**25%**, not 100%, and burned the month's budget about four times slower than it should have.

The worse consequence, and the one that made this the most serious finding in the file: **an
edge-side outage fired nothing at all.** If Cloudflare or the ALB stops delivering merchant traffic,
the kubelet keeps probing and vmagent keeps scraping from *inside* the cluster. `request_rate5m`
stays healthy, every ratio goes to a clean zero, `absent()` is false and the P95 goes NaN — and
checkout is completely unreachable from the internet with no alert firing anywhere.

Both halves of all four ratios now carry `route="POST /api/checkout"`. A `checkout:business_rate5m`
rule records the business route on its own, and `CheckoutNoBusinessTraffic` fires on no business
traffic *while the pods are still reporting* — the conjunction being what separates an edge outage
from a dead scrape, so the latter pages once rather than twice.

### 2. The aggregate alerts had no minimum-traffic guard — fixed, and it had to ship with the first

`clamp_min(…, 1e-9)` protects against *zero*, not against *tiny*. One request in five minutes is a
rate of 0.0033 — far above the clamp — so one 5xx in a quiet window is a 100% ratio, and
`CheckoutErrorRateHigh` plus both burn alerts would page for it.

This is the part worth remembering: **finding 1 was accidentally masking finding 2.** The probe floor
kept the denominator at a few req/s, so a single 5xx read as ~0.3% and nothing fired. That was an
accident of the defect, not a design — which means route-scoping the denominators *removed the thing
that was protecting the alerts*, and shipping fix 1 alone would have traded a blind SLI for a pager
that goes off every quiet night. All three aggregate alerts now carry
`checkout:business_rate5m > 0.05` as a conjunction.

`CheckoutDigestFailing` already had such a guard (`> 0.2` req/s per digest), which is part of why the
omission on the aggregates looked like an oversight rather than a decision.

### 3. `checkout:error_ratio5m_by_digest` has no series for a healthy digest

Covered under [panel 3.2](#3-deploy--canary-scoped-by-digest). The numerator drops digests with no 5xx,
so the recorded series exists only for digests that have failed recently. This is *correct for the alert*
— an alert must not fire on a digest it has no data for — and *wrong for a dashboard*, which must
distinguish zero from unknown. A second recording rule with an `or`-zero-fill, used by dashboards only,
would give both without a second definition of the numerator living in a panel.

### 4. Absolute request rates are doubled in steady state

Covered at the head of [the dashboards](#the-dashboards). The `VMServiceScrape` selector matches both
Services, both expose the `metrics` port — deliberately, so the canary's series do not vanish exactly
while the analysis is judging it — and Argo Rollouts points both at the same ReplicaSet when no rollout
is in flight. Each pod is therefore scraped twice, with series differing only in `service`, and
VictoriaMetrics' deduplication does not apply because the label sets differ.

No ratio or quantile is affected. `checkout:request_rate5m` is, and so is the 0.2 req/s guard in
`CheckoutDigestFailing` (effectively 0.1 in steady state) and the 0.1 req/s floor in the analysis's
`receiving-traffic` metric. The visible symptom is a request-rate graph that halves when a rollout starts
and doubles when it ends. A `metricRelabelConfigs` drop of the `service` label, or scraping via a
`VMPodScrape` instead of two Services, would resolve it; both need verifying against a running cluster
before being called a fix.

### 5. A panicking handler produced no series at all — fixed

`observe()` ran after `next.ServeHTTP` with no `defer`, so a panic skipped it entirely: no 5xx, no
latency sample, no count. `net/http` recovers at the connection level and closes, so the request was
invisible to every rule in this file, to the canary analysis and to the budget alerts — the only
evidence being a stack trace in a container log nothing aggregates and an ALB-generated 502 nothing
scrapes. For an availability SLI, the one failure it must never miss is the one where the process
broke.

Observation now runs in a `defer` in `instrument` that recovers, logs with a stack, and writes a 500.
It recovers rather than re-panicking, deliberately: letting the panic reach `net/http` drops the
connection, so a client posting a payment gets a transport error instead of a status it can reason
about, and the ALB turns it into a 502 carrying no route label. The recorder tracks whether the
response was committed, so a 500 is never written over a response the handler had already begun. See
also [Sentry](#sentry-for-app-errors-and-where-the-boundary-sits) — the recover block is the natural
first capture point.

### 6. Smaller notes

- **`absent()` has a lookback.** Once a series has existed, `absent()` only becomes true after the
  staleness/lookback window elapses (5 m by default), on top of `for: 10m`. Detection of a dead scrape is
  therefore ~15 minutes, which is reasonable for this alert but is not the 10 minutes the rule appears to
  say.
- **The burn alerts never reset at a month boundary.** Deliberate, and explained under
  [SLO1](#slo1--monthly-checkout-api-availability--999) — but it does mean the alerts enforce a rolling
  30-day budget while the objective is stated per calendar month, and the two will disagree in a report.
- **Nothing in the rules can distinguish tenants.** `merchant_id` is correctly not a metric label, so an
  outage confined to one merchant below a few percent of traffic is unalertable here by construction.
- **`enforcedNamespaceLabel` would silently break every rule.** If the VMAlert this `VMRule` is loaded
  into ever sets it, every expression gains `namespace="observability"` — the namespace the rule lives in
  — and matches nothing, while the rules still look correct in Git. Nothing in this repository sets it;
  worth checking on first install, alongside the VMAgent's `serviceScrapeNamespaceSelector` actually
  selecting the `checkout` namespace, since the `VMServiceScrape` lives there and the stack lives in
  `observability`.

---

## What is not observable here

Short, and complete as far as it is known. Each line is a thing a reviewer would otherwise have to
discover.

- **No tracing.** No spans are created anywhere. The collector is deployed, has no exporter, and receives
  nothing. There is no way to decompose a latency number into edge, ALB, handler and database, which is
  the decomposition a checkout path most needs.
- **No RUM.** This is an API, so the browser belongs to the merchant and is not ours to instrument. What
  is genuinely missing is the client-perceived view, and the closest available substitute is Cloudflare's
  edge timing — which is the next line.
- **Cloudflare metrics are not in the same place, or any place.** No Logpush and no Analytics/GraphQL
  pull. Edge cache status, request volume at the edge, WAF block counts and the rate limiter's
  mitigations (300 requests per 60 s, `tf/modules/edge`) exist only in Cloudflare's own Security Events.
  So a merchant blocked at the edge never appears in the SLO, and an edge-side outage is the invisible
  case in [weakness 1](#defects-found-reading-the-rules).
- **No ALB or ingress metrics.** No CloudWatch exporter, and ALB access logs are not enabled (the
  guardrails log bucket is sized for them — "and, later, load balancer logs"). This is why SLO2 is
  measured at the service rather than at the ingress as the brief asks, and it means ALB-generated 5xx —
  502s from a pod draining badly, or from the panic case above — are invisible to every rule here.
- **No log destination — which is not the same as no log pipeline.** The service logs structured JSON to
  stdout, which is right, and the OTel collector DaemonSet really does read every node's container logs
  and enrich them with Kubernetes attributes. There is simply nowhere for them to go: the chart's
  `config:` block names `debug` as the exporter, which writes a count and drops the records. Logs are
  therefore still node-local, still lost when a pod is deleted, and still reachable only with
  `kubectl logs` — so the tenant-mismatch warning and the malformed-`TENANT_HOSTS` warning, both written
  specifically to be seen, are seen only by someone who already knows to look. The distinction matters
  because the fix is an exporter, a backend, persistent queueing and a redaction policy — not a pipeline
  — and because a collector that is `Running` and discarding is the harder of the two states to notice.
  Expanded under [the OTel stub](#be-precise-about-the-otel-part).
- **No synthetic probe of the business endpoint.** `healthgate.sh` runs only during a deploy, from a
  GitHub runner, and probes `GET /healthz` — not `POST /api/checkout`. So there is no continuous
  black-box check from outside the cluster, and in combination with
  [weakness 1](#defects-found-reading-the-rules) that is the gap that lets an edge outage pass
  unnoticed. A scheduled workflow, or a Cloudflare Worker cron, posting a synthetic checkout and
  exporting the result is the smallest thing that closes it.
- **No saturation metric from the service.** No in-flight gauge, no queue depth. `http_requests_in_flight`
  is the one that distinguishes slow from overloaded.
- **No database observability,** because there is no database. Postgres is a stub per the brief, so there
  are no connection-pool, query-latency or replication metrics, and the `time.Sleep` that stands in for
  the work shows up in the histogram as a very well-behaved 10–50 ms.
- **No per-tenant view,** by design — see weakness 6.
- **No alert routing.** Six alerts, two severities, and no Alertmanager receiver configured anywhere in
  this repository.
- **`/metrics` is on 9090.** Any dashboard, scrape config, runbook step or port-forward written against
  `:8080/metrics` is wrong; 8080 answers 404, and the DAST job in `validate.yml` asserts that it does.
- **None of these rules has been evaluated.** They are authored and rendered — `kubectl kustomize` builds
  the `VMRule` cleanly — not fired. No expression has been parsed by a PromQL parser, no alert has been
  tested against a series feed, and no label used in a query has been checked against a real scrape. The
  next section is what would change that.

---

## How to verify a rule without a cluster

This repository's position is that nothing has been executed, so the useful question is what can be
established offline, and — more importantly — what each offline check does **not** prove.

**1. `kubectl kustomize gitops/platform/observability`**

Proves the kustomization builds, the `namespace: observability` transformer applies, and the YAML is
well-formed. Does **not** parse a single PromQL expression, check the `VMRule` against the CRD's schema,
or notice that an alert references a recording rule that does not exist. It is a floor.

Note that CI does not currently run it: `validate.yml` renders both checkout overlays and the platform
chart, and `scripts/check-yaml.py` parses every YAML file in the repository with duplicate-key
detection — so `slo-rules.yaml` is parsed, but as YAML. **No gate in this repository has an opinion about
the PromQL inside it.** Adding the render is one line in the existing `render the overlays` step.

**2. `promtool check rules` — the parser gate, and this one is now wired**

> Steps 1 and 2 below are no longer a manual recipe: `validate.yml` renders the platform
> kustomizations, lifts the `VMRule`'s `.spec` and runs `promtool check rules` over it on every pull
> request, with `promtool` pinned by version and verified against the checksum Prometheus publishes.
> The commands are kept here because they are what to run locally before pushing, and because step 3
> — the one that would catch a wrong expression — is still unwired.

A `VMRule` is not a Prometheus rule file, but it contains one: `.spec` has exactly the shape
`promtool` expects under a top-level `groups:` key.

```sh
yq '.spec' gitops/platform/observability/slo-rules.yaml > /tmp/rules.yaml
promtool check rules /tmp/rules.yaml
```

That rejects a syntax error, an unknown function, a malformed duration, a bad label matcher, a
`for:`/`interval:` that will not parse, and a recording-rule name that is not a valid metric name. It is
the single highest-value offline check available and it needs no network and no cluster.

Two caveats: `promtool` validates **PromQL**, so a rule using a VictoriaMetrics MetricsQL extension would
be rejected while being perfectly valid in production. Every expression in this file is deliberately pure
PromQL, which is worth keeping — it means this check stays usable. And `promtool` has no idea whether a
metric or a label exists, so it will happily accept a query against `status="500"` that can never match.

**3. `promtool test rules` — the check that would catch the real defects**

Unit tests for alerts: you declare input series as a time series feed and assert which alerts are firing
at which minute. This is what would have caught both of the serious weaknesses above — feed 3 req/s of
`route="GET /healthz",status="2xx"` plus zero business traffic and assert that *something* fires, and it
does not; feed one 5xx into an idle window and assert `CheckoutErrorRateHigh` stays quiet, and it does
not. It would also pin the burn-rate arithmetic: at 1.44% errors sustained, the fast alert fires; at
1.43% it does not.

No such tests exist. They are the single thing most worth adding alongside this document, they run in
CI with no cluster and no credentials, and they are the only check in this list that tests *behaviour*
rather than *syntax*.

**4. `vmalert -rule=… -dryRun`**

VictoriaMetrics' own validator, which understands MetricsQL and the `VMRule` group semantics. Closer to
production than `promtool` and the right check if a rule ever needs a MetricsQL extension. It needs the
`vmalert` binary rather than a running VictoriaMetrics.

**5. Label existence, against the DAST container rather than a cluster**

The gap `promtool` leaves — "does this label exist" — is closable offline, because `validate.yml` already
runs the real image and curls `http://127.0.0.1:9090/metrics`. That output is the authoritative label set
the process emits. A script that extracts every label name used in `slo-rules.yaml` and asserts each
appears either in that output or in a small allowlist of labels the scrape adds (`namespace`, `pod`,
`service`, `container`, `endpoint`, `job`, `instance`, `rollouts_pod_template_hash`) would catch the
class of bug this document was most at risk of: a query against a metric or label that does not exist.
That check does not exist yet; the ingredients for it all do, in a job that already runs.

**6. What proves nothing**

- That the YAML parses. The broken `digest` label shipped past a YAML parser, a unit test and a `grep`.
- That Grafana renders the panel. An empty graph and a correct graph of an idle service are the same
  picture, which is why [panel 1.7](#1-checkout-slo--error-budget) exists.
- That `kubectl kustomize` succeeds. See 1.
- Anything about the VictoriaMetrics address in the `AnalysisTemplate`, the VMAgent's namespace
  selectors, or whether `enforcedNamespaceLabel` is set. Those are properties of an installed chart and
  need a first install, which is why they are register rows rather than claims.

---

## Register rows

For the README's Mock & Non-Execution Register.

| What | State | What would ship next |
| --- | --- | --- |
| **Grafana dashboards** | specified as panels-with-queries in `dashboards.md`; no dashboard JSON and no provisioning ConfigMap exists, so Grafana arrives with the chart's upstream dashboards only | one `ConfigMap` per dashboard in `gitops/platform/observability`, labelled `grafana_dashboard: "1"` for the chart's sidecar, transcribed from the queries in `dashboards.md` |
| **SLO rules: parsed in CI, still not evaluated** | `validate.yml` now renders `gitops/platform/observability`, lifts the `VMRule`'s `.spec` into a Prometheus rule file and runs `promtool check rules` over it as a blocking gate — so the expressions are syntax- and type-checked on every pull request. What is still unrun is `promtool test rules`, the pass that catches a *wrong* expression rather than an invalid one, and nothing has checked a query's labels against a real scrape | rule unit tests with a synthetic series feed — which is the gate that would have caught the denominator defect above offline, instead of a careful read of `app/main.go` |
| **Availability SLI not route-scoped** — **fixed, see defect 1 above; this row is kept for the reasoning** | `checkout:error_ratio*` used to divide 5xx by *all* namespace traffic, probes and scrapes included — ≈3.2 req/s of permanent 2xx in production. The latency rule is route-scoped; the ratios are not. A total failure of `POST /api/checkout` reads as ~25%, and an edge-side outage fires nothing at all | `route="POST /api/checkout"` on both halves of each ratio, plus a traffic-level alert on the business route — and a minimum-traffic conjunction on the aggregate alerts in the same change, because the probe floor is currently what stops one 5xx in a quiet window from paging |
| **Absolute request rates doubled** | the `VMServiceScrape` selector matches both the stable and canary Services, both expose `metrics`, and Rollouts points both at the same ReplicaSet in steady state — so every pod is scraped twice and `checkout:request_rate5m` reads 2×. Ratios and quantiles are unaffected; a traffic graph halves when a rollout starts | drop the `service` label with `metricRelabelConfigs`, or scrape pods directly with a `VMPodScrape`; verify against a running cluster before calling either a fix |
| **Panics are unmeasured** — **fixed; kept for the reasoning** | `observe()` used to run after `next.ServeHTTP` with no `defer`, so a panicking request produced no counter, no latency sample and no 5xx — invisible to every SLO rule. `app/main.go` now observes inside a `defer` that recovers, logs with a stack and writes a 500 if the response is uncommitted | a `defer`/`recover` in `instrument` that observes a `5xx` and writes a 500, which also becomes the first Sentry capture point |
| **No Alertmanager receiver** | seven alerts with `severity: page`/`ticket` and no receiver, route or inhibition rule configured anywhere in this repository, so a firing alert pages nobody | an Alertmanager config with routes matching those severity labels and a dead-man's-switch route, as chart values or a `VMAlertmanagerConfig` |
| **OTel collector collects and discards** | `opentelemetry-collector` 0.183.2 is declared as a DaemonSet with the `logsCollection` and `kubernetesAttributes` presets, so a real log pipeline runs on every node — but its `config:` block exports to `debug`, which writes a count and drops every record. It is worse than no collector because it reads as working: the DaemonSet is Running, the Application is Healthy, and the `observability` namespace carries a deliberate PSA `baseline` exception justifying it | an `exporter` and explicit `pipelines`; **VictoriaLogs** as the backend, since the VictoriaMetrics stack is already in this namespace and its chart repository is already in the AppProject's `sourceRepos`; `file_storage` plus a `sending_queue`, without which a collector restart loses what it buffered during the incident; and a retention and redaction policy at the collector, which is where redaction belongs on a checkout path |
| **No traces at all** | the service is stdlib-only with a hand-rolled Prometheus endpoint — no OTel SDK, no `TracerProvider`, no context propagation, and `traceparent` appears nowhere — so the collector's traces pipeline has no producer even before the exporter question. Latency is a number with no decomposition into edge, ALB, handler and database | `go.opentelemetry.io/otel` + `otelhttp` in the service and `otelsql` once Postgres exists, a `traceparent` injected at the edge, gateway-mode collection with tail sampling, and a trace store — accepting that it ends the empty-dependency-graph property the signed artefact currently rests on |
| **Sentry not integrated** | no SDK, no DSN, no mention of Sentry in the repository. The boundary, the capture points and the PII rules are designed in `dashboards.md` and nothing is wired | the DSN through the already-wired-and-unused `ExternalSecret`, `release` set to the image digest, `sendDefaultPii: false`, request bodies never captured, and no cross-tenant `merchant_id` in any payload |
| **Edge and ingress telemetry absent** | no Cloudflare Logpush or Analytics pull and no CloudWatch exporter, and ALB access logs are not enabled — so WAF blocks, rate-limiter mitigations, ALB queueing and ALB-generated 5xx are invisible, which is why SLO2 is measured at the service rather than at the ingress | Logpush to the account log bucket, and a CloudWatch exporter or ALB access logs in the metrics pipeline |
| **No synthetic probe of the business endpoint** | `healthgate.sh` runs only during a deploy and probes `GET /healthz`, never `POST /api/checkout`, so there is no continuous black-box check from outside the cluster | a scheduled workflow or Cloudflare Worker cron posting a synthetic checkout against a reserved merchant id, exporting success and latency |
