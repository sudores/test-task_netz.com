# Cost notes

What this platform spends money on, which choices were made for cost, and what each of those choices
accepts in exchange. Part 5 of the brief asks for Karpenter versus Cluster Autoscaler, Cloudflare
versus CloudFront, the node autoscaling policy, asset caching, and a daily budget guardrail with an
alert and a pipeline toggle. Each gets a section.

## There are no dollar totals here, and that is deliberate

Nothing in this repository has been applied (see the README's [Mock & Non-Execution
Register](README.md#mock--non-execution-register)), there is no AWS account behind it, and there is no
usage data — no request counts, no GB egressed, no node-hours. A monthly figure produced from those
conditions would be a number with a decimal point and no provenance, and the one thing worse than not
knowing the bill is believing a fabricated one.

So this document names each line's **pricing model** — per GB, per vCPU-hour, per request, per event,
per configuration item, per key — because the model is what decides whether a line grows with
traffic, with the fleet, with time, or not at all; it reasons about **relative** magnitude; and it
quotes a unit rate only where that rate is a published list price, says so, and never multiplies it by
an invented volume. Figures already written into this repository's comments
(`tf/modules/network/variables.tf` on NAT and endpoints, `tf/modules/detection/main.tf` on AWS Config,
`tf/s3_state/evidence.tf` on KMS) are reused and attributed, not re-derived. Anything marked
**unverified** must be read off the pricing page or the account before it is quoted to anyone.

## Where the money actually goes

| Line | Priced by | Grows with | For this platform |
| --- | --- | --- | --- |
| EKS control plane | per cluster-hour, flat | nothing | One per account, so it doubles with environments ([0004](docs/decisions/0004-state-in-each-account.md)). The rate rises on extended support, which is why `tf/main.tf` pins 1.35 and says why |
| Nodes | per instance-hour, plus Auto Mode's management fee on Auto capacity | pods, and how well they pack | The large line in almost every case |
| NAT gateway | per gateway-hour **and per GB processed** | egress volume × zone count | The per-GB half is the one people forget |
| ALB | per hour plus **LCU-hours** (new and active connections, processed bytes, rule evaluations) | traffic shape, not just volume | One per environment, shared by both hostnames (`group.name` in `gitops/apps/checkout/base/ingress.yaml`) |
| Cross-AZ traffic | per GB, both directions | zone-crossing chatter | The required zone spread buys availability and pays for it here |
| EBS | per provisioned GB-month | nodes and PVCs | Node volumes plus the VictoriaMetrics PVC |
| Log / metric ingestion | per GB ingested, then per GB-month stored | verbosity and retention | Control-plane logs and flow logs only; app metrics deliberately not |
| Internet egress | per GB | traffic | Here that is origin → Cloudflare, which is ordinary egress — see the edge section |
| Detective controls | per event, per vCPU-hour, per GB scanned | the fleet and its API activity | New since the security work; own section below |
| KMS | per key-month, plus per request | number of keys | Five customer-managed keys per account |

Two structural facts shift the weight between those lines.

**Observability is self-hosted, not CloudWatch.** `charts/platform/values.yaml` deploys
`victoria-metrics-k8s-stack` with `vmsingle.spec.retentionPeriod: 30d` plus Grafana, and an OTel
collector as a DaemonSet. Application metrics therefore cost nodes and one EBS volume rather than
per-metric and per-GB CloudWatch charges — which, for a Prometheus-shaped metric set with per-route
and per-status labels, is the difference between a flat line and one that grows with cardinality. The
trade: the metrics pipeline is ours to run, and it sits on Auto Mode capacity (no `nodeSelector`,
unlike the admission add-ons), so a consolidation decision can move it.

**CloudWatch still carries two things**: the control-plane log group (`api`, `audit`,
`authenticator`, 90-day retention, `tf/modules/cluster/variables.tf`) and production's VPC flow logs
(30-day retention, `tf/modules/network/variables.tf`). Audit logs on a busy cluster are voluminous and
flow logs are the most voluminous thing here by a wide margin, which is why their retention is the
shortest in the stack and why staging runs without them.

### The cost-visibility gap, which is the real problem

`tf/providers.tf` sets `default_tags` to `Project`, `Environment`, `ManagedBy`, and
[0003](docs/decisions/0003-default-tags-via-alias.md) already states the consequence: **`default_tags`
only covers what Terraform creates.** On EKS that exclusion is most of the interesting spend — the
**ALB** comes from the Ingress via Auto Mode's load balancer controller, **EBS volumes** from PVCs via
its block-storage driver (including the largest volume on the cluster, VictoriaMetrics'), and **Auto
Mode's nodes and ENIs** from launch templates AWS owns and does not expose. `tf/modules/cluster/main.tf`
already says that last part about hardening; the same sentence applies to tags.

So Cost Explorer will show `Environment` correctly on the VPC, NAT gateways, registry, buckets and
keys — and show the nodes, ENIs, volumes and load balancer as untagged. It will get the small lines
right and leave the big ones unallocated.

**What the repository does have**, and it is half an answer: `policy/templates/required-labels.yaml`
enforces `app.kubernetes.io/name`, `part-of` and `zenith.ai/environment` on every workload in the
`checkout` namespace, with a comment saying explicitly that this is the in-cluster half of cost
allocation. `gitops/platform/namespaces/limits.yaml` then bounds what the namespace can request at
all — 8 CPU / 16Gi requested, 40 pods, `services.loadbalancers: "0"` — sized to fit a stable set plus
a canary at 100%, because a quota that refuses a normal rollout halfway through is a worse failure
than the runaway it guards against. That quota is a genuine cost control: a bad replica count, or a
canary that never finishes and leaves two full-size ReplicaSets running, stops at admission rather
than in the bill.

**What is missing:**

1. **Nothing tags controller-created resources.** No `alb.ingress.kubernetes.io/tags` on the Ingress,
   no `NodeClass`/`NodePool` object anywhere in `gitops/` (the cluster uses Auto Mode's two built-in
   pools, so there is no object to put `spec.tags` on), no `StorageClass` with tag specification.
   Grepping `gitops/` and `charts/` for `/tags` returns nothing.
2. **Nothing consumes the labels.** No OpenCost, no Kubecost, and **EKS split cost allocation data**
   is not enabled, so pod-level spend is enforced-to-be-attributable and never attributed.
3. **There is no cost dashboard.** A budget alert is a threshold, not a breakdown, so the first
   question after it fires — *which* line moved — has no answer in this repository today.

`default_tags` on EKS is a cost-allocation story about the VPC, not about the cluster. Closing that is
cheap and is the highest-value unimplemented item in this document.

## Karpenter vs Cluster Autoscaler for this workload

The honest framing first: **this platform already runs Karpenter.** EKS Auto Mode *is* AWS-operated
Karpenter — the same `karpenter.sh/v1` NodePool API, with the controller, node AMIs, node IAM role,
instance profile and SQS interruption queue operated by AWS
([0002](docs/decisions/0002-auto-mode-over-karpenter.md), `tf/modules/cluster/main.tf`). So the real
comparison is three-way — Cluster Autoscaler, self-installed Karpenter, managed Karpenter — and this
cluster runs the third for the bulk of its compute and something very close to the first for the
admission path.

### The cost mechanism, not just the verdict

**Cluster Autoscaler scales a shape somebody else chose.** It watches for unschedulable pods and
raises the desired count of an ASG whose instance type was fixed when the group was created. Every
scale-out is "one more of *that*", and the arithmetic is unavoidable: a pod requesting 100m CPU and
128Mi — exactly what `gitops/apps/checkout/base/rollout.yaml` requests — landing alone on an
`m6i.large` has 2 vCPU and 8 GiB billed against it. **You pay for the difference between the shape you
were given and the shape your pods are.** CA can only recover that by removing whole nodes once they
drain, and its scale-down is conservative by design, because it was built when being wrong about a
node meant an outage.

**Karpenter prices the pods instead of the group.** It reads pending pods' requests, affinities,
topology constraints and tolerations and asks EC2 for instances that fit them, chosen across families
and sizes rather than from one ASG. Then it **consolidates**: when the same pods fit on cheaper
capacity it provisions the replacement, drains the old node and terminates it. That converts
fragmentation into an ongoing saving rather than a scale-out-only one, and that is the whole cost
argument for Karpenter.

**It also converts fragmentation into churn**, which rarely makes the comparison table. Nodes are
replaced while nothing is wrong, and every replacement is a drain:

- **a PodDisruptionBudget becomes load-bearing.** `gitops/apps/checkout/base/pdb.yaml` uses
  `maxUnavailable: 1`, and its own comment names this: a PDB that blocks drains blocks cluster
  upgrades *and Auto Mode's consolidation*. `minAvailable: 2` against staging's two replicas would
  have blocked every drain forever;
- **image-pull and cross-AZ traffic is re-paid.** A replaced node pulls every image again — in
  production across the ECR interface endpoints (`private_registry_endpoints = true`), in staging
  across the single NAT gateway as billed data processing;
- **stateful things must be pinned or they move.** CoreDNS is pinned off Auto capacity with a
  `requiredDuringScheduling` nodeAffinity on AWS's own `eks.amazonaws.com/compute-type` label
  (`tf/modules/cluster/main.tf`), precisely so a consolidation decision cannot evict cluster DNS.
  VictoriaMetrics is **not** pinned — its PVC follows it, but a metrics gap during consolidation is a
  gap in exactly the window a dashboard gets consulted.

### Where Cluster Autoscaler still wins

- **Predictable baseline capacity.** If you need three nodes of a known size at all times, an ASG
  with `min_size = 3` says so in one line. Karpenter's equivalent is a NodePool plus a pod whose only
  job is to hold capacity.
- **Node groups pinned for licensing, GPU or Windows.** Where the family is dictated from outside,
  the flexibility Karpenter sells is worthless because there is nothing to choose between.
- **Reservations and Savings Plans tied to instance families.** The sharp one. A Compute Savings Plan
  is family-agnostic, but an EC2 Instance Savings Plan and an RI are tied to a family in a region, and
  a consolidating provisioner will happily move the workload off the family you committed to.
  Karpenter and a family-scoped commitment pull in opposite directions; a fixed ASG and a
  family-scoped commitment are the same decision written twice.
- **Workloads that churn badly.** A long drain, a slow start, or a PDB tight enough to stall
  consolidation spends more on replacement than it saves on packing.

### Why the managed node group here is effectively that case

`tf/main.tf` declares one node group, `platform`:

```
prod      m6i.large   min 3 / max 6 / desired 3   ON_DEMAND, Bottlerocket, 50 GiB data volume
staging   t3.large    min 1 / max 3 / desired 1   ON_DEMAND, Bottlerocket, 30 GiB data volume
```

tainted `zenith.ai/pool=platform:NoSchedule`, with ArgoCD, Gatekeeper, Ratify, external-secrets and
Argo Rollouts tolerating it (the `*platformTolerations` anchor in `charts/platform/values.yaml`).

The requirement is a **known baseline that must not be interrupted to save money**: it runs the
controllers that admit and reconcile everything else, so three nodes across three zones is a quorum
requirement for ArgoCD's `redis-ha` and the admission webhooks, not a throughput estimate. There is
nothing for a provisioner to optimise — the answer is "three of these, always" — and consolidating the
admission path would be actively wrong, because the thing being drained is the thing that admits its
own replacement. `min 3 / desired 3` with headroom to 6 is the correct, boring answer, and that it is
a managed node group rather than a NodePool is the argument for CA being made in the one place it
applies.

The mixture's cost is already written down in [0002](docs/decisions/0002-auto-mode-over-karpenter.md)
and `tf/modules/cluster/main.tf`: an Auto-Mode-only cluster needs no `vpc-cni`, `kube-proxy` or
CoreDNS add-on because AWS operates them, and the moment non-Auto compute joins all three are required
again. The node group buys scheduling independence for admission and costs three add-ons back — which
is why it stays small, and why its bounds are a quorum rather than a capacity plan.

### The Auto Mode management fee

Auto Mode charges a **per-instance management fee on top of the EC2 rate** for Auto capacity. It is a
real line item and it is the price of not owning Karpenter's controller, its roughly 200 lines of IAM,
its node role and instance profile, its SQS interruption queue and the EventBridge rules feeding it,
its discovery tags and its upgrade cadence — plus, here, the AWS Load Balancer Controller and the EBS
CSI driver, which Auto Mode also operates.

**The rate is unverified and is deliberately not quoted**;
[0002](docs/decisions/0002-auto-mode-over-karpenter.md) says the same and asks this document to
quantify it, which cannot be done honestly without the pricing page. What can be reasoned about is the
shape: the fee is proportional to Auto capacity, additive to an instance rate Karpenter would have
paid anyway, and avoided entirely on the managed node group — so it scales with exactly the part of
the fleet that scales with traffic. The unwind path in 0002 is three steps precisely so that "the fee
exceeds the operational burden it removes" stays a decision we can revisit. It has never been true
that running Karpenter yourself is free; the engineer-days it costs are simply not in the EC2 bill
where somebody would see them.

## Cloudflare vs CloudFront at the edge

### The two pricing models

**CloudFront** bills per GB of data transferred out to the internet (tiered by volume, priced by the
edge location's region), plus per 10,000 HTTP/HTTPS requests, plus optional features and invalidations
beyond a free allowance. Its structural advantage is the one usually missed: **AWS does not charge
data transfer out from an AWS origin to CloudFront**, so S3 → CloudFront and ALB → CloudFront origin
fetches are free of AWS egress and the only per-GB charge on the path is CloudFront's own.

**Cloudflare** bills a **plan fee** — flat per zone for Pro/Business, negotiated for Enterprise — with
bandwidth effectively unmetered, and charges separately for products rather than traffic: Cloudflare
for SaaS custom hostnames beyond an included allowance, Workers, Logpush, Argo. The structural
disadvantage mirrors CloudFront's advantage: **origin → Cloudflare is ordinary internet egress**,
billed per GB from the ALB, because Cloudflare is a third party on the internet as far as AWS is
concerned.

| | CloudFront | Cloudflare |
| --- | --- | --- |
| Origin → edge | free (AWS waives DTO to CloudFront) | billed per GB as internet egress from the ALB |
| Edge → client | per GB, tiered, plus per request | included in the plan fee |
| Cost curve | linear in traffic | flat, then a plan step change |
| Cache miss costs | a request charge | AWS egress, again |

For high-egress cache-friendly traffic, CloudFront's free origin fetch plus one metered hop is hard to
beat; for unpredictable volume, unmetered bandwidth is. **For this workload neither is decisive**,
because a checkout API's responses are small JSON documents: the bill is dominated by request count
and ALB LCUs, not GB. The cost comparison, conducted honestly, does not decide the question.

### What actually decided it

**Cloudflare for SaaS.** The product requirement is per-merchant custom domains, each with its own
certificate, issued and renewed without us touching anything. `tf/modules/edge/main.tf` implements
that with `cloudflare_custom_hostname` plus `cloudflare_custom_hostname_fallback_origin`: one DV
certificate per merchant hostname, HTTP validation so the merchant need only point DNS at us, and a
fallback origin derived from the public hostname so the two cannot end up in different zones. A
hostname sits `pending_validation` until the merchant acts, which is surfaced rather than waited on
because Terraform cannot make someone else change their DNS.

CloudFront can serve many hostnames, but the equivalent is ACM certificates and distribution aliases
managed per merchant with validation we drive — turning merchant onboarding into a Terraform change
per merchant, in a repository that deliberately has no per-run inputs
([0001](docs/decisions/0001-one-stack-env-from-credentials.md)). Cloudflare for SaaS is the product
built for this shape; CloudFront is a CDN that can be made to do it.

**The WAF.** `cloudflare_ruleset` in the `http_request_firewall_managed` phase executes Cloudflare's
managed ruleset in production (`waf_enabled = local.env == "prod"`). AWS WAF is a capable equivalent
billing per web ACL per month, per rule, and per million requests; Cloudflare's is in the plan. Since
the plan is already paid for the custom hostnames, the managed rules are marginal — which is also why
staging's missing WAF saves nothing (the zone is shared, so the ruleset is already paid for;
`tf/modules/edge/README.md` makes the same point).

Two further edge controls are free configuration rather than product: the rate limit (`http_ratelimit`
phase, 300 requests per 60s keyed on `ip.src` and `cf.colo.id`, **the same in both environments**) and
the operational-endpoint rules (`/metrics` blocked outright, `/version` throttled to 30 per 60s so the
deploy health gate still works).

### The cost this choice accepts

1. **Data leaves AWS to a third party and comes back.** Every cache miss and every API request is
   billed as AWS internet egress from the ALB, where a CloudFront topology would pay nothing for that
   hop. On a JSON API the absolute volume is small, but the asymmetry is structural and worsens the
   moment anything large is served through the origin.
2. **A second vendor** — a second control plane, status page, support relationship and place to look
   during an incident, and specifically **the one long-lived credential in a platform that otherwise
   holds none.** `tf/modules/edge/README.md` is direct about it: Cloudflare has no OIDC or STS-style
   federation for API tokens, so there is no short-lived equivalent to ask for. The token is
   zone-scoped, read from Secrets Manager by CI, and rotated on a calendar. The gap is structural.
3. **The directly-reachable ALB is a consequence of this topology.** Cloudflare is a separate network,
   so the origin needs a public listener for Cloudflare to reach it — and
   `gitops/apps/checkout/base/ingress.yaml` sets `scheme: internet-facing`, so anyone who learns the
   ALB hostname (a DNS lookup, or a certificate-transparency search) bypasses the WAF, the rate limit
   and HSTS. The README calls this the largest exposure in the design. CloudFront has the same class
   of problem and a cheaper fix: an origin access control header, or for S3 an OAC that makes the
   bucket unreachable except through the distribution. Here the fix is Authenticated Origin Pulls
   verified at the ALB, an inbound-CIDR list from `data.cloudflare_ip_ranges`, or a Cloudflare Tunnel
   — and only the Tunnel removes the public listener. Worth noting the cost direction: a Tunnel would
   also *reduce* the bill, replacing an internet-facing ALB and its LCUs with an outbound connection.
   It is tracked as a security item rather than here because availability, not cost, is the reason to
   be careful with it.

## Node autoscaling policy

What is actually configured, read from the files named, and what each piece costs.

**Auto Mode's built-in NodePools.** `tf/modules/cluster/variables.tf` sets
`auto_mode_node_pools = ["system", "general-purpose"]` and its validation accepts only those two.
There are no custom NodePools and no NodeClass in this repository, so instance-type selection,
consolidation policy, disruption budgets and node expiry are all AWS's defaults.

> **Cost consequence.** The provisioner that decides most of the compute bill is running on defaults
> we have not configured. That is the Auto Mode trade at face value: we do not pay for a NodePool's
> maintenance, and we do not get to say "spot for general-purpose", "nothing larger than `xlarge`",
> "prefer arm64" or "consolidate only when empty". Those four are the levers that would move an Auto
> Mode bill most, and all four need a NodePool — a Kubernetes object, and therefore ArgoCD's to own
> rather than Terraform's. **This is the largest unexercised cost lever in the platform.**

**The managed node group's bounds.** As above: prod three `m6i.large`, staging one `t3.large`, both
`ON_DEMAND` Bottlerocket with a 4 GiB gp3 OS volume plus a 50/30 GiB gp3 data volume, and
`max_unavailable_percentage = 33` so a group update replaces one of three at a time.

> **Cost consequence.** Three on-demand `m6i.large` running continuously in production is a floor; it
> does not scale down and is not meant to. The `max = 6` is never reached by anything automatic —
> there is no Cluster Autoscaler installed and Auto Mode does not manage managed node groups — so
> **`max_size` here is a manual ceiling, not an autoscaling bound**, which matters before anyone reads
> it as elasticity. Staging's `t3.large` is burstable on purpose, because those controllers idle most
> of the day; the caveat is the CPU-credit model, where unlimited mode bills for sustained bursts.

**PodDisruptionBudget**: `maxUnavailable: 1`.

> **Cost consequence.** This is the PDB shape that lets consolidation proceed. A PDB that blocks
> drains blocks consolidation, which means Auto Mode keeps paying for nodes it has decided it does not
> need. Usually filed under availability; on a consolidating provisioner it is a cost control in both
> directions.

**Topology spread**: `maxSkew: 1` across `topology.kubernetes.io/zone`, `whenUnsatisfiable:
DoNotSchedule` — required, not preferred.

> **Cost consequence, pulling two ways.** It costs **cross-AZ data transfer**, billed per GB in both
> directions, for every request the ALB sends to a pod in another zone. And it costs **packing
> efficiency**: an even spread means six pods cannot be satisfied by filling two large nodes in one
> zone. `preferred` would be cheaper and would silently pack every replica into one zone exactly when
> capacity is tight — which is the moment the spread existed for; the Rollout's comment says so. For a
> payment path the correlated-failure cost is worth more than the transfer charge, and the transfer
> charge is real.

**Requests versus limits**, from `gitops/apps/checkout/base/rollout.yaml`:

```yaml
requests: { cpu: 100m, memory: 128Mi }
limits:   { cpu: "1",  memory: 128Mi }
```

CPU is burstable with 10× headroom; memory request equals limit, which makes the pod **Guaranteed**
QoS.

> **Cost consequence, and why it is right for a payment path.** Scheduling and provisioning bill on
> *requests*, so six production replicas reserve 600m CPU and 768Mi — a fraction of one node, well
> inside the namespace quota. The CPU headroom is free until used and then shared, which is the right
> shape for a handler whose P95 is the SLO, because throttling shows up directly in that number.
>
> Guaranteed memory is the deliberate purchase. Under `Burstable` the kubelet may evict this pod to
> make room for something else, ranking candidates by how far they exceed their request.
> `requests == limits` removes the checkout pod from that calculation: it cannot be evicted for a
> burstable neighbour, and it is the last thing reclaimed under node pressure. What it costs is the
> headroom — 128Mi is reserved whether used or not, and the pod OOM-kills at 128Mi rather than
> borrowing. For a payment path that is the correct direction: an evicted pod mid-request is a failed
> payment and a reconciliation problem, and never having that conversation costs a few tens of
> mebibytes per replica. It works because the service is a standard-library JSON handler with no cache
> and no connection pool, so its memory is genuinely flat and the ceiling is a ceiling rather than a
> guess. The same shape would be wrong the day it gains a pool or a cache, when 128Mi stops being a
> protective floor and becomes a limit that OOM-kills under load. The number is right *because* the
> workload is flat, not because Guaranteed is always right.

**The namespace ceiling** (`gitops/platform/namespaces/limits.yaml`): a `LimitRange` supplying
defaults (100m/128Mi requested, 500m/512Mi limited, 2 CPU / 4Gi maximum per container) and the
`ResourceQuota` described earlier. `services.loadbalancers: "0"` is a cost control as much as a
security one — a `LoadBalancer` Service in this namespace would be a second ALB nobody reviewed.

## Asset caching

### What is actually configured

**At the edge** (`tf/modules/edge/main.tf`, the `cache` ruleset in the
`http_request_cache_settings` phase), two rules, created unconditionally in both environments:

- `starts_with(http.request.uri.path, "/assets/")` → `cache = true`, with `edge_ttl` and `browser_ttl`
  both in `respect_origin` mode and a 24-hour fallback for responses arriving without a
  `Cache-Control`, and `serve_stale.disable_stale_while_updating = false`;
- `starts_with(http.request.uri.path, "/api/")` → `cache = false`.

`respect_origin` rather than `override_origin` is right for assets versioned by content hash: the
origin is the authority on how long its own bytes live, and the fallback applies only when the origin
forgot to say. Serving stale while revalidating is safe for the same reason — a stale content-hashed
object is a *correct* object, so an origin outage degrades to "assets still work".

**What a cache hit avoids paying for**, per request: AWS internet egress from the ALB to Cloudflare, an
ALB LCU's worth of new connection, processed bytes and rule evaluation, a cross-AZ hop if the chosen
target is in another zone, a pod's CPU, and — once assets come from S3 — an S3 GET charge and S3's own
transfer. Five metered lines collapsed into one cache lookup, which is why a hard cache on static
assets is the cheapest performance work available. `cache = false` on `/api/` avoids nothing and is
not supposed to: it prevents one merchant's checkout state being served to another, which is the only
consideration that matters there.

**At the bucket** (`tf/modules/assets/main.tf`): a private bucket — `BucketOwnerEnforced` so ACLs are
rejected outright, full public-access block, versioning on, SSE-S3 by default with SSE-KMS and
`bucket_key_enabled` available when a key is passed — and two lifecycle rules:

- `expire-noncurrent-versions` after `noncurrent_version_retention_days`, which `tf/main.tf` sets to
  **90 in production, 14 in staging**;
- `abort-incomplete-multipart-uploads` after 7 days.

Plus server access logging into the account log bucket, whose own lifecycle expires objects at 90 days
and noncurrent versions at 7.

**What the lifecycle avoids paying for.** Versioning is on, so every overwrite leaves the old bytes
billed per GB-month indefinitely unless something expires them; on a content-hash scheme where every
build writes new keys that accumulates quietly. Noncurrent-version expiry is what makes versioning
affordable rather than a slow leak. The multipart rule is the invisible one: aborted uploads leave
parts that are **billed as storage and are not listed as objects**, so they do not show up in a
bucket's size until somebody looks for them specifically.

### What is not configured, and should be said out loud

**There are no storage-class transitions** — no `transition` blocks, no
`aws_s3_bucket_intelligent_tiering_configuration` — so every current object stays in S3 Standard for
life. Behind a hard edge cache that is defensible, since the edge absorbs the reads and origin access
is sparse. It is also a decision that cannot be made properly without access patterns, and
Intelligent-Tiering carries a per-object monitoring charge that makes it the wrong answer for a bucket
of many small objects. It is in the ranked list as a *measure first* item, not an omission.

**The `/assets/` cache rule currently has no origin behind it.** This is the important sentence here.
The edge's only origin is `var.origin_hostname`, the ALB (`cloudflare_dns_record.app`), and the
checkout service registers `/healthz`, `/readyz`, `/version`, `POST /api/checkout` and `/metrics`
(`app/main.go`). **There is no `/assets/` handler.** The bucket is private with public access blocked
and is read server-side through the `assets-reader` IRSA role. So today `/assets/anything` reaches the
ALB and gets a 404 from the mux, and the rule caches nothing.

That is forward-looking configuration rather than a bug — it is correct for the design and costs
nothing to have in place early — but "assets are cached at the edge" is not a claim this
configuration can make yet. Two ways to make it true, with different bills: **S3 as a second
Cloudflare origin** for the `/assets/` prefix (cheapest per request, no application code, misses billed
as S3 → Cloudflare egress), or **the service proxies the bucket** using the IRSA role it already has
(bucket stays private with no new credential path, pays a pod and an ALB LCU on every miss).

### `Cache-Control: no-store`, and the sharp edge in it

`app/main.go` sets, in the `instrument` middleware that wraps every route:

```go
h.Set("Cache-Control", "no-store")
```

with the comment "A checkout response is per-request by definition; a cached one is a wrong one." That
is correct for a checkout API and for the right reason: the header is set at the origin rather than at
the edge, because an API whose posture depends on a proxy loses it the moment somebody reaches the
origin directly — which, given the directly-reachable ALB, is not hypothetical. `no-store` rather than
`no-cache` also forbids writing the response to disk anywhere on the path, which is the right
instruction for a response that may carry payment state.

And it is **irrelevant to assets**, because assets are not served by this service. The non-obvious
consequence is worth stating: **if `/assets/` is ever implemented inside this service, the middleware
will stamp `no-store` on every asset response, the edge rule is in `respect_origin` mode, and
Cloudflare will correctly refuse to cache a single byte.** The cache would be configured, enabled and
silently ineffective — exactly the failure class this repository keeps flagging. The header would need
scoping to the API routes, or the asset handler would need to override it; either way it is a change to
make deliberately rather than discover from a bandwidth bill.

## The daily budget guardrail and the pipeline pause toggle

The mechanism is real, small, and has a sharp edge. It lives in `tf/modules/guardrails/main.tf`,
`tf/modules/cicd-identity/main.tf`, `tf/modules/detection/main.tf` and `.github/workflows/deploy.yml`.

### Why daily

```hcl
daily_budget_usd = { prod = 250, staging = 60 }[local.env]
```

`aws_budgets_budget.daily`, `time_unit = "DAILY"`, and the comment in both `tf/main.tf` and the module
says why: **a monthly budget tells you about a month that is already spent.** A runaway starting on the
3rd crosses a monthly threshold around the 28th, when the money is gone and the alert is a status
report. A daily budget crosses within a day — and more usefully it makes the *rate* the alarmed
quantity rather than the total, which is what you want to know about a cluster that can scale.

The budget carries **no cost filter**, which is correct and is a direct dividend of
[0004](docs/decisions/0004-state-in-each-account.md): one environment is one account, so account-level
spend *is* this environment's spend. No tags to get right, no linked-account filter to maintain, and no
way for an untagged resource to escape — which matters given that the tagging gap above means the
biggest resources *are* untagged. A tag-filtered budget would be the control that quietly covered
nothing; this one cannot be.

Two notifications, deliberately different in kind:

| Threshold | Type | For |
| --- | --- | --- |
| 80% (`budget_alert_at_percent`) | `FORECASTED` | warning before the money is spent |
| 100% | `ACTUAL` | the one that justifies tripping the pause |

Worth verifying before relying on the first: AWS Budgets requires several weeks of historical spend
before it will produce a forecast, so a **`FORECASTED` notification on a brand-new account does not
fire** until Budgets has enough history. The `ACTUAL` notification works from day one. That is a
documented Budgets behaviour, **unverified here**, and it means the first weeks of an account are
covered by the 100% threshold only.

The control itself is effectively free: AWS Budgets charges per budget per day beyond a small free
allowance, and one budget per account sits inside it. What it costs is the KMS key below.

### How the alert reaches a human — and the gap

`aws_sns_topic.alerts` (`${name}-cost-alerts`), encrypted with a **customer-managed** KMS key, with a
topic policy allowing `budgets.amazonaws.com` to publish, conditioned on `aws:SourceAccount`.

The key is not optional, and the comment in `tf/modules/guardrails/main.tf` is the best thing in the
module. SNS server-side encryption requires the **publisher** to hold `kms:GenerateDataKey*` and
`kms:Decrypt` on the key; for an AWS service publisher — Budgets here, EventBridge in
`modules/detection` — that permission can only come from the *key policy*, and an AWS-managed key's
policy cannot be edited. So a topic encrypted with `alias/aws/sns` accepts publishes from IAM
principals and **rejects them from services**: nothing errors during apply, the console shows an
encrypted, correctly configured topic, and the notifications never arrive. The budget alerts this
section is about were going nowhere until a customer-managed key was introduced. One key at the
roughly-a-dollar-a-month rate this repository already uses is the cheapest bug fix in the stack — and
the two alert topics share one key rather than having one each, because a key is priced per key and
the two have the same threat model.

**The gap this section used to describe — fixed, and the narrower version that remains.**

What was here said `tf/main.tf` did not pass `budget_subscriber_emails`, so the budget notification
published into a correctly encrypted, correctly scoped SNS topic with zero subscriptions: the alert
fires and nobody is told. It called that the most important finding in the document and said the fix
was one argument at one call site.

It was, and the argument is now passed — `tf/main.tf`'s `module "guardrails"` block sets
`budget_subscriber_emails = local.alert_email_addresses`, the same list `module "detection"` uses, so
cost and security alerts cannot drift to different recipients.

The narrower fact that survives, and the reason this is rewritten rather than deleted: the **topic**
still has no `aws_sns_topic_subscription`. Delivery rides on AWS Budgets' own
`subscriber_email_addresses` instead, which is deliberate — Budgets emails directly, so a human is
told even if the topic is misconfigured, and the topic stays available for a future non-email
subscriber. The `PendingConfirmation` caveat below still applies, because an unconfirmed SNS
subscription is indistinguishable from a working one until something tries to publish.

The gap the brief anticipates applies on top, as `modules/detection`'s own comment records for the
security topics: an **email subscription is created in `PendingConfirmation`** and stays there until a
human clicks a link in their inbox, while Terraform reports it created either way. So even once the
cost topic has a subscription, *"the topic has a subscriber"* is not a claim this configuration can
make — only that it asked for one. The same is true today of every security alert in
`modules/detection`. Anything that depends on an alert arriving needs either a confirmed subscription
verified out of band, or a delivery path that needs no human click: an HTTPS subscription to a chat
webhook, or a Lambda, both confirmed automatically.

### How `deploys_enabled` gates the deploy workflow

`aws_ssm_parameter.deploys_enabled` at `/${var.name}/deploys_enabled`, Standard tier (free), value
`"true"` at creation, with `lifecycle { ignore_changes = [value] }`.

`ignore_changes` is the point, not a convenience: an operator flips this during an incident and the
next apply must not quietly flip it back. **Terraform manages the parameter's existence; its value is
operational state.** That is also why the README's "Common changes" table says pausing production
deploys needs no Terraform at all.

The read side, in `deploy.yml`'s `publish` job:

```bash
enabled="$(aws ssm get-parameter --name "${PARAMETER}" --query 'Parameter.Value' --output text)"
if [ "${enabled}" != "true" ]; then
  echo "::error::deploys to ${ENVIRONMENT} are paused (${PARAMETER}=${enabled})."
  echo "Someone paused them on purpose. Find out why before setting it back to true."
  exit 1
fi
```

Three details in that placement are worth defending. It runs **before the image is pushed** — the
comment says "the first irreversible act of a deploy is putting bytes in a registry", and checking
afterwards would mean a pause that still costs storage and still leaves a digest somebody could promote
by hand. It runs after the ECR session, because it needs the role. And it compares against the literal
`"true"` rather than testing falsiness, so a parameter holding `maybe`, an empty string or a typo
pauses deploys rather than permitting them: the comparison **fails closed**.

### The asymmetry that makes it safe

| Principal | On `deploys_enabled` |
| --- | --- |
| deploy role | `ssm:GetParameter` **allowed**, scoped to that one parameter ARN (`cicd-identity`, `ReadDeployToggle`) |
| Terraform exec role | `PutParameter`, `DeleteParameter`, `DeleteParameters`, `LabelParameterVersion`, `UnlabelParameterVersion` **denied** on that ARN (`DenyUnPausingDeploys`) |
| anybody at all | every write is a CloudTrail event matched by `aws_cloudwatch_event_rule.pause_switch_written` and published to the security topic |

The deploy role may read the switch and may not write it, so **the pipeline cannot un-pause itself**.
That was already true in the sense that the deploy role was never granted the write — but the Terraform
role holds `PowerUserAccess`, which includes `ssm:PutParameter`, so the un-pause was one API call away
for the role that can also delete the budget that tripped it. The deny closes that, and
`modules/cicd-identity` states its cost: creation is also a `PutParameter`, so the pipeline can no
longer create the parameter. Consistent with a platform whose first apply is human — but a **deleted**
parameter is a break-glass apply to restore.

That failure mode is sharper than it looks. If the parameter is gone, `aws ssm get-parameter` returns
`ParameterNotFound`, the step is under `set -euo pipefail`, and the step fails — so **deploys stop**,
in both environments, until break-glass restores it. That is the right direction to fail in (a missing
cost brake should not read as "no brake") and it is a real availability dependency on one Standard-tier
parameter. It belongs in the on-call runbook.

### What happens to a rollback when deploys are paused

**Nothing. Recovery is unaffected, by construction rather than by luck.**

`.github/workflows/rollback.yml` does not read the parameter, declares `permissions: {}` at the
workflow level with `contents: write` on its one job, assumes **no AWS role at all**, and has no
`environment:` and therefore no approval gate. Its header states the reasoning — "a gate on the
recovery path is a gate on the recovery" — and what makes that safe is that it can only select a digest
already recorded in `known-good.json` for that environment, verified against every historical version
of that file via `git log`, so an override cannot smuggle in arbitrary bytes. Rolling back is a change
to a file in Git; ArgoCD notices and Argo Rollouts converges.

The automatic path is the same file: `deploy.yml`'s `rollback` job is
`uses: ./.github/workflows/rollback.yml`, on `failure() && needs.gate.result == 'failure'`. So an
automatic rollback holds no cloud credentials either and is likewise untouched by the pause.

A pause that blocked recovery would be a serious design error — a cost control that prevents fixing an
outage. The ordering closes it from the other side too: because the pause check is the first thing in
`publish`, a pause can only ever stop a deploy *before* anything moves, so there is no state in which
the toggle strands a half-promoted canary that then cannot be rolled back.

### What the guardrail does not do

1. **It stops new versions, not spend.** The toggle gates `deploy.yml`. It does not stop ArgoCD syncing
   what is already in Git, Auto Mode provisioning nodes for traffic, the ALB, the NAT gateways or
   GuardDuty. A runaway driven by *traffic* or by a provisioning loop is untouched by it. What bounds
   those is the namespace `ResourceQuota` and the node group's `max_size` — and, for Auto Mode,
   nothing, because there is no NodePool with a limit.
2. **Nothing trips it automatically.** The budget notification emails its subscribers and publishes to SNS; the
   parameter is flipped by a human. An automated path — SNS to a Lambda that writes `false` — needs a
   principal allowed to write the parameter, which is exactly the authority the deny removes from
   everything that exists. That is the right trade for now: a cost brake that can slam itself on
   during a traffic spike is an availability risk dressed as a cost control, and it should arrive as a
   deliberate change with its own blast-radius argument.
3. **It cannot say what moved.** `deploys_enabled` is one bit; the follow-up question needs the cost
   visibility the first section says is missing.

## New cost lines from the security hardening

Real money nobody asked for, in here because that is the only honest place for it.

**CloudTrail.** One account trail, multi-region, with log-file validation and SSE-KMS. **The first copy
of management events is free** and this is the first copy, so the management selector (read *and*
write, because reconnaissance is all reads) costs nothing but S3 storage. The paid line is the **S3
object-level data event** selector, charged **per event**, enabled in **both** environments
(`object_level_s3_events = true`, with the comment that an audit trail existing only where nothing
unexpected happens is an audit trail of the wrong account).

Two things about its scope matter to the bill. It correctly **excludes the trail's own bucket** via
`not_starts_with` on `resources.ARN`, because every delivered log file is a `PutObject`, which is
itself a data event, which produces another log file — left in, the trail generates its own traffic and
bills for it. It does **not** exclude anything else, so it also charges for every object written to the
account **log** bucket (S3 server access logs for the assets bucket land there) and for every state
write to the `-tfstate-` bucket. Narrowing the selector to the assets bucket, or at minimum adding the
log bucket to the exclusion, is a one-line change and is in the ranked list.

There is deliberately **no CloudWatch Logs destination** for the trail, and the reasoning is a cost
one: Logs bills per GB ingested for *everything the trail logs*, including the high-volume data events,
and there is no way to send only management events to Logs without a second trail — which is charged
per event. The alarms come from EventBridge instead, which reads the same events and costs nothing; the
accepted consequence is that investigating history means Athena over the bucket rather than Logs
Insights.

**GuardDuty.** One detector per account, `finding_publishing_frequency = "FIFTEEN_MINUTES"`, five
features driven per environment from `tf/main.tf`:

| Feature | Priced by | prod | staging |
| --- | --- | --- | --- |
| `S3_DATA_EVENTS` (`object_access`) | volume of S3 data events analysed | on | on |
| `EKS_AUDIT_LOGS` (`cluster_audit`) | volume of EKS audit events analysed | on | on |
| `LAMBDA_NETWORK_LOGS` (`function_network`) | Lambda invocation volume | on | on |
| `RUNTIME_MONITORING` (`node_runtime`) | **per vCPU-hour across the monitored fleet** | on | **off** |
| `EBS_MALWARE_PROTECTION` (`volume_malware`) | **per GB scanned** | on | **off** |

The expensive three in practice are EKS audit log monitoring (a busy control plane emits a great many
audit events, and this is on in both environments), runtime monitoring and malware protection. Staging
drops exactly the two whose unit is the fleet rather than the activity, and `tf/main.tf` owns the
consequence: a compromise of staging is meant to be discovered by the same findings that would appear
in production, and discovering it a few hours later there is acceptable where it is not in a checkout
path.

Runtime monitoring's per-vCPU-hour unit deserves a note, because it is the one line here that scales
with **the autoscaler's decisions**: every node Auto Mode provisions for a traffic spike adds
vCPU-hours of runtime monitoring on top of its instance rate and its management fee. Its agent is
installed via `EKS_ADDON_MANAGEMENT` rather than by hand — not a cost choice but the only version that
works, since Auto Mode's nodes come from launch templates we do not control and a hand-installed agent
would not survive a node replacement.

**AWS Config is deliberately omitted on cost**, with the reasoning and the reversal trigger in
`tf/modules/detection/main.tf` and `tf/modules/detection/README.md` so they sit next to the code that
would have created it. Config bills **per configuration item recorded** (the module's comment quotes
0.003 USD per item and 0.001 per rule evaluation), and an EKS cluster whose Auto Mode capacity replaces
nodes, ENIs and volumes continuously records items continuously — a node replacement is dozens of items
across several resource types. Against a *daily* budget of 250 USD in production that is a plausible
double-digit monthly line for information this platform would consult during an incident and never
otherwise, measured against a trail that already answers who did what. The reversal trigger is written
down: a compliance obligation asking for configuration history, or drift that is not reconstructible
from one stack's state — and then it goes in recording **changed items only**, not all supported types.
That omission is written in three places because an omitted detective control looks exactly like a
forgotten one, and because the deny boundary in `modules/cicd-identity` names Config actions, so
silence would read as a claim that Config exists.

**ECR enhanced scanning.** `tf/modules/registry/main.tf` sets `aws_ecr_registry_scanning_configuration`
to `ENHANCED` with `scan_frequency = "CONTINUOUS_SCAN"` and a `*` filter, on by default in **both**
environments. That is Amazon Inspector, billed per image scanned initially and per image for continuous
rescanning, in both accounts, for every image retention keeps — 100 build images in production and 30 in
staging (`keep_last_images`), plus the bounded set of release-tagged images, plus the cosign signature
and attestation artifacts, which deliberately match no expiry rule at all because a signature has to
outlive the image it signs. Continuous rescanning is the right call (a CVE published after the build is
exactly what a build-time scan cannot catch) and it means `keep_last_images` is a cost knob in two
places, not one: storage and scanning.

**KMS.** The hardening *added* two keys — the evidence key (`tf/s3_state/evidence.tf`, "one key, one
dollar a month") and the alerts key shared by both alert topics. Counting the whole stack honestly
there are **five** customer-managed keys per account, each at the per-key monthly rate plus per-request
charges:

| Key | Owner | Why customer-managed |
| --- | --- | --- |
| `alias/zenith-tfstate` | `tf/s3_state/main.tf` | key-level audit on state, revocation without a bucket-policy change |
| `alias/zenith-cloudtrail` | `tf/s3_state/evidence.tf` | reading the trail is an auditable event; revocation is a key-policy change |
| `alias/zenith-<env>-alerts` | `tf/modules/guardrails/main.tf` | the only way an AWS service publisher can be granted encrypt rights |
| the secrets key | `tf/modules/secrets/main.tf` | Secrets Manager material |
| the EKS secrets key | `tf/modules/cluster/main.tf` (`create_kms_key = true`) | envelope encryption for Kubernetes secrets in etcd |

Per-request charges are kept down where it matters: `bucket_key_enabled` on both the evidence and
assets buckets caches the data key per bucket rather than per object, which on buckets of many small
objects is the difference between pennies and real money — both comments say so.

Two keys deliberately **not** created, each saving a key fee and naming what it costs: the us-east-1
global alerts topic is unencrypted, because KMS keys are regional and a second key there would be a
dollar a month to protect the name of an IAM API call (scanners will flag it; the justification is the
comment rather than a suppression); and the account log bucket uses SSE-S3, because log delivery writes
as a service principal and a customer-managed key there means maintaining a key policy for the logging
service in exchange for no confidentiality gain on request metadata.

**Object Lock, not taken on the evidence bucket**, is also a cost decision, and
`tf/s3_state/evidence.tf` is explicit: COMPLIANCE-mode retention cannot be shortened or removed by
anybody including root, so **every object is paid for until its window expires regardless of the
lifecycle rule** — and a wrong retention period on an append-only trail bucket is a multi-year bill
nobody can cancel. The evidence bucket therefore expires at 400 days with a plain lifecycle rule, while
the state bucket takes 7-day GOVERNANCE lock where the volume is tiny and the window short.

## Staging's cost posture

Staging's divergences are a deliberate set of trades, required by the brief and listed in the README
under [Staging's deliberate weaknesses](README.md#stagings-deliberate-weaknesses). Here they are with
the saving and the risk side by side.

| Divergence | Where | Saving | Risk accepted |
| --- | --- | --- | --- |
| `t3.large` not `m6i.large` | `tf/main.tf` node group | a burstable rate, and a smaller instance | credit exhaustion under a sustained load test makes staging's latency unrepresentative; unlimited mode bills for the burst |
| 1 node not 3 (max 3 not 6) | same | two thirds of the pool's instance-hours plus two 30 GiB volumes | no quorum for ArgoCD's Redis or the admission webhooks; a node loss is a staging outage |
| 2 replicas not 6 | `overlays/staging/kustomization.yaml` | four replicas' requested capacity | the canary's finest step is 50% of traffic, so staging cannot rehearse a small-weight canary |
| single-replica ArgoCD | `high_availability = local.env == "prod"` | a second controller, repo server, applicationset controller and API server, plus one Redis instead of a three-node `redis-ha` with anti-affinity | if ArgoCD is briefly unavailable there, nothing is serving traffic and a sync just waits — the cheapest of these |
| one NAT gateway | `single_nat_gateway = local.env != "prod"` | **roughly 90 USD a month at three zones** (the repository's own figure, `tf/main.tf`), before cross-AZ charges | every private subnet depends on one zone staying healthy — a correlated failure that arrives during the zone event you are already handling |
| no ECR interface endpoints | `private_registry_endpoints = local.env == "prod"` | **roughly 7 USD a month per endpoint per zone** (`tf/modules/network/variables.tf`), two endpoints × zones | pulls cross the single NAT and are billed as data processing; a NAT-zone failure stops new pods pulling images |
| flow logs off | `flow_logs = local.env == "prod"` | the largest CloudWatch ingestion line in the stack | **no record of what talked to what** in the environment most likely to be compromised first. `tf/modules/edge/README.md` calls this one illegitimate |
| no WAF managed rules | `waf_enabled = local.env == "prod"` | **nothing** — see below | staging's origin is protected only by TLS, the ingress and IAM, and it is where unreviewed code lands first |
| shorter retention | secrets recovery 7 vs 30 days; asset noncurrent versions 14 vs 90; images kept 30 vs 100 | small storage and Secrets Manager lines | a deleted staging secret is recreated rather than recovered; a shallower rollback history |

Three corrections to the usual telling of that table.

**The rate limit is no longer one of them.** `tf/main.tf` passes
`rate_limit = { requests_per_period = 300, period = 60 }` with no `[local.env]` map, and
`tf/modules/edge/variables.tf` sets `nullable = false` with a default so there is no way to express "no
rate limit" at all. It used to be `null` for staging, which meant the environment running production's
exact bytes — the platform's central promise — ran it with the throttle taken out. An unthrottled
byte-for-byte replica of a checkout API is the best place in the world to develop an exploit before
firing it at the real one, and it was a quiet default rather than a decision anybody made. The saving
was zero: a rate limit is configuration, not a product.

**The missing WAF saves nothing either.** `tf/main.tf` passes the *same* `zone_id` to both
environments, so the Cloudflare plan and its managed ruleset are already paid for by production.
Turning managed rules off in staging reduces no bill; it is a brief requirement honoured literally, and
`tf/modules/edge/README.md` says so. (The shared zone is also a real operational hazard — a
`kind = "zone"` ruleset is the single entrypoint for its phase, so whichever environment applies last
owns the rules — which is a correctness problem rather than a cost one, documented there.)

**Log retention is not actually shorter in staging**, which is easy to assume.
`tf/modules/cluster/variables.tf` sets `log_retention_days = 90` as a module default with no
per-environment override, so staging's `api`/`audit`/`authenticator` logs are ingested and stored on
production's terms. `tf/modules/guardrails/variables.tf` sets the access-log bucket to 90 days and its
description refuses to make it an environment knob on purpose: retention is a property of the log,
staging's volume is a fraction of production's, so shortening it saves pennies and costs the one thing
staging logs are for — the history of what the pipeline did. Defensible; just not "shorter retention in
staging", and the ingestion half of the control-plane logging bill is not reduced by retention at all.

The thread through the legitimate entries: staging is cheaper in the dimensions where failure means *an
environment whose job is to be rebuilt gets rebuilt*, and identical to production where a difference
would make it a worse test or a softer target. Flow logs are the one entry that fails that test on its
own terms, and it is reported rather than quietly accepted.

## The cheapest unimplemented wins, ranked

What I would do first if handed a bill — ranked by value per hour of work, not by size of saving.

1. **Subscribe something to the cost-alerts topic.** `module "guardrails"` passes no
   `budget_subscriber_emails` and the module creates no subscription, so the guardrail this document is
   largely about currently alerts nobody. One argument at one call site. Prefer an HTTPS subscription to
   a chat webhook over email, because email sits in `PendingConfirmation` until a human clicks while
   Terraform reports it created. Then confirm the security topics' existing email subscriptions out of
   band, for the same reason. Costs nothing; it is the difference between a control and a decoration.

2. **Narrow the CloudTrail data-event selector.** It charges per event for object access across every
   bucket except the trail's own — including the account access-log bucket, which receives an object
   stream *generated by* the asset reads the selector exists to watch, and the state bucket. Add them to
   the `not_starts_with` list, or scope the selector to the assets bucket by ARN prefix. One line, in
   both environments, against a line that grows with asset traffic.

3. **Tag what the in-cluster controllers create, and turn on split cost allocation data.**
   `alb.ingress.kubernetes.io/tags` on the Ingress; a `StorageClass` with tag specification for
   CSI-created volumes; and for nodes and ENIs the only hook is a custom `NodePool`/`NodeClass`, which
   is item 4 anyway. Then enable **EKS split cost allocation data** so the labels
   `policy/templates/required-labels.yaml` already enforces actually attribute pod-level spend. This
   reduces the bill by nothing; it is first-equal on value because every other decision here is
   guesswork without it.

4. **Author a `NodePool` and `NodeClass` for the general-purpose Auto Mode capacity.** Today the
   provisioner that decides most of the compute bill runs on AWS's defaults, and the four levers that
   would move it most — spot for interruption-tolerant work, an instance-size ceiling, arm64 preference,
   and an explicit consolidation policy — all need that object. It belongs in `gitops/` as an ArgoCD
   Application, not in Terraform, because it is a Kubernetes object. Start with the size ceiling and the
   consolidation policy; add spot only behind a workload-by-workload argument, because a checkout path
   is not obviously interruption-tolerant.

5. **Graviton for the platform node group.** `m7g.large`/`m6g.large` instead of `m6i.large` is a
   standing discount on the three on-demand instances that never scale down, and the interface already
   supports it: `instance_types` and `ami_type` are both per-group inputs
   (`tf/modules/cluster/variables.tf`), so it is an entry change in `tf/main.tf` plus
   `BOTTLEROCKET_ARM_64`. The service is a standard-library Go binary, so a multi-arch build is
   `--platform` in the build action; the blocker is arm64 image availability for the platform add-ons
   (Gatekeeper, Ratify, external-secrets, Argo Rollouts, VictoriaMetrics, the OTel contrib collector),
   which has to be checked chart by chart. Do staging first.

6. **Spot capacity for staging's platform pool.** `capacity_type` is already a per-group input
   defaulting to `ON_DEMAND`, so staging is `{ prod = "ON_DEMAND", staging = "SPOT" }[local.env]` at one
   call site. The quorum argument that makes production on-demand does not apply to a single-node
   staging pool that already has no quorum, and the risk — an interrupted admission controller — is an
   environment whose job is to be rebuilt. Keep production on demand.

7. **Decide the `/assets/` path.** Today the edge cache rule caches nothing because no origin serves
   that prefix. Either front the bucket from Cloudflare (cheapest per request) or proxy it from the
   service using the IRSA role it already has — and if the latter, scope the `no-store` header to the
   API routes first, or the cache will be configured, enabled and silently ineffective. Either way,
   measure before adding Intelligent-Tiering or IA transitions: per-object monitoring charges make
   tiering the wrong answer for many small objects, and there is no access data yet.

8. **Revisit staging's control-plane log retention.** 90 days of `audit` logs for an environment whose
   job is to be rebuilt is the one retention value in the stack that looks like a default rather than a
   decision, and `tf/modules/cluster/variables.tf` has no per-environment override. The ingestion half
   is not reduced by retention, so this is storage-only — which is why it is last, and why it should be
   argued against the `guardrails` module's position that retention is a property of the log rather than
   of the environment.

Not on this list, deliberately: Savings Plans and Reserved Instances. They are the largest available
saving on the three always-on production nodes and the wrong thing to buy before item 3 — committing a
year of spend against a bill you cannot yet attribute is how an organisation ends up paying for capacity
it has since moved off. The one worth considering early is a **Compute** Savings Plan sized to the
managed node group's floor, because it is family-agnostic and so does not fight the consolidating
provisioner the way an EC2 Instance Savings Plan would — the Karpenter-versus-commitment tension from
the first section, arriving as a purchasing decision.
