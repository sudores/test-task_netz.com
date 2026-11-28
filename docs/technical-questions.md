# Technical questions

The brief asks for any three of six. All six are answered, because each one touches something this
repository actually decided, and skipping three would mean skipping the decisions.

Nothing below was tested against a running system — see the README's
[Mock & Non-Execution Register](../README.md#mock--non-execution-register). The last section says
what I would check first.

## Q1 — pod-A resolves and reaches `*.svc.cluster.local`, but external hostnames fail

Resolution works, so the name already became an address: the failure is on the path to that address,
after DNS has done its job. Every candidate below shares one reason in-cluster traffic survives it —
a ClusterIP is DNAT'd by kube-proxy to a pod address inside the VPC CIDR, and that destination is
matched by the VPC's own local route, which cannot be removed, does not traverse a NAT gateway and
does not need an internet gateway. Pod-to-pod is the one path that works when nothing else does.
Seven things produce this symptom, and each has a cheap discriminator.

**No default route to a NAT gateway, or a NAT gateway in a private subnet.** The SYN leaves the pod,
reaches the node's route table, finds no `0.0.0.0/0`, and is dropped locally — the connection times
out rather than being refused.
`aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=<the node's subnet>` and
look for `0.0.0.0/0 → nat-*`; a NAT gateway placed in a private subnet instead of a public one gives
the same timeout, because the gateway itself then has no route out. This is the candidate I would
check first here, because `tf/modules/network/main.tf` builds three tiers and one of them is
designed to behave exactly this way: `intra_subnets = local.isolated_subnets` is a route table with
no NAT gateway and no internet gateway at all, intended for the database. A pod scheduled there —
which happens the moment somebody adds those subnet ids to the cluster's `subnet_ids` or to a custom
`NodeClass` subnet selector — fails every external hostname while S3 keeps working, because the
gateway endpoint is attached to the isolated route tables on purpose. Partially-working egress is
the tell: S3 fine, everything else dead, means routing, and specifically this tier.

Staging adds a second shape of the same fault. `single_nat_gateway = local.env != "prod"` gives the
whole VPC one gateway in one zone, so an impairment of that zone takes egress from pods in all
zones. The discriminator is whether failure correlates with the node rather than the pod:
`kubectl get pods -o wide` and compare two pods of the same Rollout on different nodes. If both
fail, it is not the node; if one fails, look at that node's subnet before anything else.

**A `NetworkPolicy` whose egress rule admits only in-cluster destinations.** Once any policy selects
a pod, that pod's egress is default-deny, and a rule written as
`to: [{ ipBlock: { cidr: 10.20.0.0/16 } }]` or as a `namespaceSelector` permits the cluster and
nothing beyond it. The subtlety worth stating, because it is why this looks like DNS until you prove
it is not: Service traffic is DNAT'd by kube-proxy before egress policy is evaluated against the
destination, so a rule naming the pod CIDR permits ClusterIP traffic to every service in the cluster
and still denies `0.0.0.0/0`. `kubectl get networkpolicy -A` and `kubectl describe` the ones whose
`podSelector` matches. **In this repository that cause would be the absence of a change, not a
change**: there is no `NetworkPolicy` anywhere — the word appears only in commentary in
`gitops/apps/checkout/base/rollout.yaml` and `tf/modules/cluster/README.md`. That absence is itself
worth a line in the register: the metrics listener on port 9090 is kept off the Ingress precisely so
it is unreachable from the internet, and it is reachable from every pod in the cluster.

A wrinkle specific to this cluster: policy enforcement is a `NodeClass` property on Auto Mode
capacity (`tf/modules/cluster/README.md`), and this repository ships no custom `NodeClass`, so
enforcement there is AWS's default and unverified. A policy that is enforced on the managed platform
pool and not on Auto Mode nodes — or the reverse — produces per-node behaviour that reads as a
scheduling coincidence.

**Security-group egress, including security groups for pods.** Security groups are stateful, so an
egress rule that does not cover the destination means the SYN never leaves the ENI; nothing comes
back because nothing went out. `aws ec2 describe-security-groups --group-ids <the ENI's groups>` and
read the egress set. Pod-to-pod survives because traffic on the same node never reaches the ENI at
all, and across nodes it matches the cluster security group's self-referencing rule. The repository
sets `manage_default_security_group = true` with empty ingress *and* empty egress, which is correct
and deliberate — an allow-all default security group is the most common way a private VPC turns out
not to be — but it also means any ENI that ends up on the default group has zero egress and exactly
this symptom. `aws_security_group.endpoints` in the same file is created with no egress rules
either; harmless for an endpoint ENI, and the same trap in miniature.

**SNAT disabled on the CNI.** With `AWS_VPC_K8S_CNI_EXTERNALSNAT=true` the CNI stops masquerading
pod traffic to the node's address, so packets leave carrying the pod's own address. Against a NAT
gateway that still works, because a pod IP is a VPC address and the gateway translates it. It breaks
when egress leaves through something that does not route the pod CIDR back — a transit gateway, a
peering, an on-prem path, or a NAT instance whose own tables name only the node subnets — and then
the SYN arrives and the SYN/ACK has nowhere to go. That is the honest version of the folk answer, and
it matters because the setting is only wrong in combination.
`kubectl set env daemonset/aws-node -n kube-system --list | grep SNAT`, then check whether the egress
device knows the pod CIDR. Here `addons.vpc-cni` is `{ most_recent = true, before_compute = true }`
with no `configuration_values`, so SNAT is at its default on managed nodes; on Auto Mode nodes it is
again a `NodeClass` setting that this repository does not write.

**A node in a subnet with a different route table than you assume.** Not a configuration error so
much as a mapping error: `kubectl get pod -o wide` gives the node, `aws ec2 describe-instances
--instance-ids` gives the subnet, and one more call gives that subnet's associations. The cluster
passes `subnet_ids = module.network.private_subnet_ids`, and Auto Mode discovers its subnets from
the cluster configuration — so today nodes are in the private tier by construction. A custom
`NodeClass` with its own subnet selector is the single change that ends that guarantee, and it is a
Kubernetes object, so it would arrive through ArgoCD rather than through a Terraform plan.

**An egress proxy the pod was never told about.** If the platform expects outbound HTTP to go
through a proxy, a pod without `HTTP_PROXY`/`HTTPS_PROXY` sends a direct SYN to an address nothing
routes. `kubectl exec <pod> -- env | grep -i proxy`, and compare with a pod that works. There is no
proxy anywhere in this repository and the checkout service makes no outbound calls at all — standard
library, empty dependency graph — so this would arrive with the first sidecar or SDK, not today.

**IMDS hop limit, which is a credential failure wearing a network failure's clothes.** This one is
live here. `metadata_options.http_put_response_hop_limit = 1` on the platform node group
(`tf/modules/cluster/main.tf`) means a packet from a pod to `169.254.169.254` has its TTL decremented
crossing the veth pair and is discarded before the metadata service answers. That is the control
working: a compromised container cannot curl the node role's credentials. But an AWS SDK in a pod on
that pool with no IRSA or Pod Identity configuration falls through its credential chain to the IMDS
provider, waits out the timeout, and reports a connection error — which the operator reads as
"external hostnames fail". The discriminator is two curls:

```bash
kubectl exec <pod> -- curl -sS -m2 -o /dev/null -w '%{http_code}\n' https://example.com/
kubectl exec <pod> -- curl -sS -m2 -o /dev/null -w '%{http_code}\n' \
  http://169.254.169.254/latest/api/token
```

If only the second fails, nothing is wrong with egress. The checkout service does this correctly —
IRSA through the `checkout` service account created in
`charts/platform/templates/workload-serviceaccount.yaml` — so it is a trap for the next workload
rather than for this one.

**Triage order, and one platform-specific note.** Establish first whether the SYN leaves: a
`curl -v` that hangs at "Trying" is routing or security groups, a connection *refused* is a
destination problem rather than a path problem, and an immediate failure with no socket at all is
usually the proxy or the SDK case. Then use the cheap partition: S3 working while everything else
fails is routing and almost certainly the isolated tier; nothing leaving while in-cluster works and
routes and groups are sane is policy; everything leaving while one SDK fails is IMDS. Node-level
packet capture is the last resort and it is awkward here by design — the platform pool runs
Bottlerocket, which has no shell, so it is `kubectl debug node/<node> -it --image=...` with a
privileged container, not SSH.

## Q2 — overlapping CIDR ranges across VPCs, and the cheapest way out

Overlap means a destination address is ambiguous: two different machines answer to `10.0.1.17`, and
a router handed that address has no correct forwarding decision available. It is therefore a
**routing** problem and not a firewall one, which is the whole reason it cannot be solved with
policy: no rule, ACL or security group changes the fact that a prefix appears twice in a table that
can only hold one best match for it.

AWS makes that concrete in two different ways. **VPC peering refuses outright** — `CreateVpcPeering
Connection` fails for overlapping or identical CIDRs, and will not accept a later CIDR association
that would create an overlap. **Transit Gateway does not refuse**; it accepts both attachments and
then mis-routes, because a TGW route table resolves one best match per prefix. With identical
prefixes one attachment's propagation loses and the other silently absorbs all the traffic; with
partial overlap the more specific prefix wins, which produces direction-dependent, asymmetric
reachability — the worst outcome, because it looks intermittent rather than broken.

Ranked by what they actually cost:

**Re-address one side.** Cheap in dollars, expensive in change risk, and nearly free if done before
anything is deployed — which is the real argument, because the cost is almost entirely a function of
when you do it. In a VPC, re-addressing is not a resize: a subnet's CIDR cannot be changed, so it is
new subnets, new ENIs, new node groups, and here a cluster rebuild, because with the VPC CNI pod
addresses come from the subnet (the `/20` sizing comment in `tf/modules/network/main.tf` says so
explicitly). So the decision rule is blunt: if nothing is deployed, renumber and stop reading. The
durable version of this is allocation discipline up front — AWS VPC IPAM, or a reviewed register
that hands out one `/16` per environment before anybody applies. This repository runs the cheap
version of that discipline and writes it down: `vpc_cidr = { prod = "10.20.0.0/16", staging =
"10.30.0.0/16" }` at one call site in `tf/main.tf`, and step 6 of the README's "Add an environment"
says *pick a non-overlapping CIDR — overlapping ranges are free to avoid now and expensive once
anything is peered*.

**PrivateLink for the handful of services that genuinely need to talk.** This sidesteps routing
entirely rather than resolving it: the consumer gets an interface endpoint with an address from *its
own* VPC, so the provider's overlapping range never enters a route table on the consumer side. It
bills per endpoint-hour per availability zone plus per GB processed, and it is per-service and
unidirectional — each exposed service needs an NLB or GWLB in front of it — so it fits "three
services" and does not fit "these two networks must be flat".

**NAT at the boundary, the honest middle.** Each side presents the other a translated,
non-overlapping range; packets are rewritten in both directions. It works for arbitrary TCP and UDP
and needs no cooperation from either address plan. What it costs is that addresses stop meaning the
same thing on both sides: anything that embeds an address in a payload breaks, IP-based
authentication and allow-lists become assertions about a translator, and every log and audit trail
on one side records addresses that nobody on the other side can resolve to a host. You also now own
an appliance with its own capacity limits and failure modes. Right answer when both sides are
immovable and the traffic is ordinary.

**Transit Gateway with separate route domains.** Give each attachment its own route table and
propagate only one side's prefixes, so traffic is reachable in one direction only. This does not fix
the overlap; it decides that the overlap does not matter because only one direction was ever
required. Cheap to express and cheap to run. The cost is that the asymmetry is invisible until
somebody needs the other direction, usually during an incident.

**The decision rule**: count the services that genuinely need to talk, and ask whether either side
can be renumbered. Nothing deployed, or one side is yours and small — renumber. A handful of
services, one direction — PrivateLink. Many services, both directions, nothing renumberable — NAT at
the boundary, and accept that addresses are now local fictions. "Flat connectivity between
overlapping networks" is not on the list, because it does not exist.

In this repository the problem **cannot arise**, and that is a consequence of
[0004](decisions/0004-state-in-each-account.md) rather than luck: the environments are separate
accounts with separate VPCs and there is no peering, no transit gateway and no VPC-to-VPC path of
any kind — nothing in `tf/` creates one. The only thing that crosses between environments is an
image digest, and it travels over the public ECR API ([0005](decisions/0005-registry-per-account.md)).
The two disjoint `/16`s are the belt to that set of braces: they cost nothing and they mean the
answer does not change if a path is ever added. Where the problem *would* appear is worth naming now,
because both cases are plausible: a **shared-services account** — a central resolver, a shared
observability account scraping both environments, a bastion estate — which needs a path to both
`10.20.0.0/16` and `10.30.0.0/16` at once and must therefore not overlap either; and **merchant
VPCs**, the day a merchant wants checkout to reach a private service of theirs. That second one is
the real case, because the merchant's address plan is not ours to renumber and there will eventually
be two merchants who chose `10.0.0.0/16`. PrivateLink is the answer to design for before the first
merchant asks, not after.

## Q3 — rolling production back when a migration already added a `NOT NULL` column

You do not roll the schema back. **The column stays; the code rolls back.** The schema moves forward
only, and the rollback is a deploy of older bytes against the newer schema — which works if and only
if the migration was written to be compatible with the previous release *before* it was applied. A
`NOT NULL` column with no default is the canonical case where it was not, because the previous
release's `INSERT` does not mention the column and the database rejects the row. The dangerous window
is not the migration; it is every minute between the migration and the point where the last
deployable version that omits the column stops being a rollback target.

### Expand and contract, and the rule underneath it

- **Expand.** Add the column nullable, or `NOT NULL DEFAULT <value>` where the default is written on
  the *database* side. Ship nothing that requires it to be populated.
- **Deploy.** Code that writes the new column and tolerates `NULL` when reading it. This release is
  the one whose predecessor must still work, so it is the release where the compatibility claim is
  actually tested.
- **Backfill**, out of band, in bounded batches. A backfill is **not a migration**: it is an
  operational job that can be paused, resumed, throttled and run for a week. Putting it inside a
  migration makes the deploy hold a transaction over the whole table and turns a schema change into
  an availability event.
- **Contract**, a release later — once no deployed version you are still willing to roll back to
  omits the column: add the constraint, and drop the old column after that.

The rule that makes rollback safe, stated so it can be enforced rather than remembered: **every
migration must be compatible with the release before it, for as long as that release is a rollback
target.** The rollback window is a schema policy, not a pipeline setting.

### The Postgres mechanics that decide whether this is safe or an outage

**A database-side `DEFAULT` saves you where an application-level default does not.** The old code's
`INSERT` omits the column entirely, so a default declared in the new code's model or ORM is never
consulted — the statement that arrives has no value for the column and the database is the only
thing left that can supply one. Since Postgres 11, `ADD COLUMN ... NOT NULL DEFAULT 'x'` stores the
default in the catalog instead of rewriting the table, so it is both cheap and backward compatible.
It is the combination — `NOT NULL` *and* no default — that breaks old writers.

**Long `ALTER` statements take locks, and the lock is the outage.** `ALTER TABLE ... SET NOT NULL`
takes `ACCESS EXCLUSIVE` and scans the table. On a hot table that lock queues behind every running
query and then blocks every new one, so a migration advertised as five seconds becomes five minutes
of 503s. The Postgres-specific way out is two statements: `ADD CONSTRAINT ... CHECK (col IS NOT NULL)
NOT VALID`, which takes the strong lock only momentarily and does not scan, then `VALIDATE
CONSTRAINT` later under `SHARE UPDATE EXCLUSIVE`, which scans without blocking writes. From Postgres
12, `SET NOT NULL` recognises a validated check and skips its own scan. Set `lock_timeout` on the
migration session as well: a migration that cannot get its lock should fail fast, not form a queue
behind itself.

**The migration must not be in the same deployable unit as the code.** If the schema change runs as
an init container on the workload, or as a hook on the same ArgoCD Application, then rolling the
Rollout back re-runs the schema step — and a "down" migration executed during an incident is the
most dangerous SQL anybody writes, because it is the least tested code in the repository running
against the least understood state.

### What this platform already does, and what it does not

The implemented rollback path touches no schema at all, and that is deliberate.
`scripts/rollback.sh main "<reason>"` dispatches `.github/workflows/rollback.yml`, which resolves
the target from `gitops/apps/checkout/overlays/main/known-good.json` — the last digest that was
deployed *and then passed its health gate* — refuses any override digest that has never passed a
gate in that environment, and writes it into the overlay's `kustomization.yaml` as a signed commit
through `scripts/gitops-set-image.sh`. ArgoCD syncs, Argo Rollouts canaries back, and
`scripts/healthgate.sh` confirms the digest is serving. It holds no cloud credentials, needs no
cluster access, has no approval gate, and **has no way to reach a database**. What that buys is a
recovery path that cannot be wrong about the schema because it cannot address it.

What it leaves the operator is the part the pipeline cannot know: whether the old image can run
against the schema it will meet. Three things I would add, in this order.

1. **A migration gate in `validate.yml`**, alongside the manifest, policy and pin gates that already
   run there. For every migration file added in a pull request, refuse the shapes that cannot be
   rolled back: `ADD COLUMN ... NOT NULL` with no `DEFAULT`, `DROP COLUMN`, `RENAME`, a type
   narrowing, and `SET NOT NULL` on a column the previous release does not write. It is a check over
   the diff with a labelled, documented escape hatch — and the point is that it fails on the pull
   request, where a reviewer can argue with it, rather than at 03:00 when the argument is with
   production.
2. **A schema version in `known-good.json`.** The gate in `deploy.yml` already records `digest`,
   `repository`, `revision`, `confirmed_at` and `run`; adding the schema version observed at the
   time makes `rollback.sh` able to print *this digest ran against schema 41, the database is at 43*
   and refuse to cross that gap without an explicit flag and a reason. The wrapper exists precisely
   to show you what you are about to do; this is the most valuable thing it could show.
3. **A documented forward-fix path**, because expand/contract does not cover "the migration itself
   was wrong". That path is: pause deploys through the SSM switch in `tf/modules/guardrails` — which
   the README documents as *no Terraform: the value is `ignore_changes`d precisely so an incident
   response is not a code change* — roll the image back if it can run against the current schema,
   and if it cannot, ship a forward migration through the same reviewed pipeline rather than typing
   an `ALTER` at a production prompt. The slower path is the one that does not cause the second
   incident.

**Where the migration would actually run here is not obvious, and it is a constraint rather than a
choice.** [0009](decisions/0009-github-hosted-runners.md) accepts "no private network access from CI,
ever", and names *a database migration run from a pipeline* as one of the things that therefore needs
a different answer; the intended Postgres sits in `modules/network`'s isolated subnets, which have no
NAT gateway and no internet gateway at all. So the migration is either a Kubernetes `Job` in the
cluster — an ArgoCD `PreSync` hook on its **own** Application, in its own sync wave, with a
`hook-failed` delete policy, deliberately not on the workload Application so that a Rollout rollback
cannot re-trigger it — or a short-lived job in the account triggered by CI, which is the shape 0009
says is honest. The first is cheaper and preserves the Terraform/GitOps split in
[0007](decisions/0007-two-helm-releases-then-gitops.md); the second does not require the cluster to
be healthy, which is occasionally the entire point.

**The caveat, stated plainly: Postgres is a stub.** There is no `tf/postgres.tf` — nothing about the
database is in Terraform at all, which is what the README register says and what the repository
contains. There is no migration tool, no migration directory, and the `SecretStore`/`ExternalSecret`
pair in the overlays is wired and mounted by nothing. So everything above is a design. The parts that
are implemented are exactly the parts that do not need a database: digest-only rollback, the
known-good record, and the health gate that decides what becomes known-good.

## Q4 — why not ship logs straight from the pods

Because it makes the application's availability a function of the log backend's, and then takes the
logs away at the moment you most need them. In order of how badly each one bites:

**Coupling.** A log writer that blocks puts the backend's latency into the request path. A writer
that does not block has a bounded buffer, and a full buffer is either dropped lines or growing
resident memory. The checkout container is sized at `requests == limits == 128Mi`
(`gitops/apps/checkout/base/rollout.yaml`, Guaranteed on purpose so the kubelet will not evict it to
make room for something burstable), so a growing log buffer is not a degraded log pipeline — it is
an OOMKill. The log backend being slow becomes checkout restarting.

**You lose the logs you actually wanted.** In-process buffers die with the process. A pod killed by
an OOM, by a failing liveness probe, or by `SIGKILL` after `terminationGracePeriodSeconds` takes its
unflushed buffer with it, and those are precisely the events worth reading about. Direct shipping is
reliable exactly when nothing is wrong.

**A credential and a network path per pod.** Every workload needs the backend's credential, which
multiplies the secret surface, and a route to it, which multiplies egress. Here that is concrete: in
staging every log byte would cross the single NAT gateway (`single_nat_gateway = local.env !=
"prod"`), and `tf/modules/network/main.tf` has no interface endpoint for a logs service — only the
S3 gateway endpoint and, in production only, the two ECR endpoints. The platform would be paying NAT
data-processing charges on the highest-volume, lowest-value traffic it produces, and a NAT-zone
failure would take logging out at the same moment it took image pulls out.

**Backpressure stops being isolated.** With an agent, a backend outage degrades one component. Without
one it degrades every pod at once and identically — a correlated failure, which is the same objection
the README raises against staging's single NAT gateway, arriving during the incident you were already
handling.

**Parsing, multiline assembly and enrichment land in every language runtime.** A stack trace is N
lines that have to become one record. Kubernetes metadata — namespace, pod, node, container, labels —
is not something a process knows reliably about itself. Both get reimplemented, slightly
differently, per service.

**Cardinality, redaction and retention become application concerns.** What is indexed, at what label
cardinality, for how long, and what is stripped before it leaves the cluster are platform policies.
In the direct-ship model, changing any of them is a redeploy of every service.

**What an aggregator buys**, mapped onto those: an on-disk buffer that survives both the workload pod
and the agent's own restart; retry with backoff against one endpoint; batching, which turns many
small writes into few large ones; metadata enrichment from the API server rather than from the
application; one egress path and one credential; a single chokepoint where sampling and redaction
can be changed — so "stop logging card numbers" is one config change instead of an audit of every
service; and the ability to change backend entirely without redeploying a single workload.

**When it can be skipped.** Mostly when you already have one and have not noticed. A runtime that
writes structured records to stdout, on a platform that collects at the node level, *is* using an
aggregator: the container runtime writes to a file on the node, a node agent tails it, and the
application holds no log client at all. That is this repository's shape — `app/main.go` builds
`slog.New(slog.NewJSONHandler(os.Stdout, ...))` and never opens a socket. Beyond that: genuinely low
volume into a managed backend, where an agent is more moving parts than the thing it protects; and
short-lived development or CI environments where loss is free — `validate.yml`'s DAST job reads
`docker logs` off a container it just ran, which is exactly that case and exactly right.

**Where this repository actually stands, which is narrower and more specific than "no logging".**
The aggregator exists. `charts/platform/values.yaml` installs `opentelemetry-collector` as a
**DaemonSet** in the `observability` namespace at sync wave 1, with `presets.logsCollection.enabled`
and `presets.kubernetesAttributes.enabled` — the node-level collection and the Kubernetes enrichment
from the two paragraphs above. `gitops/platform/namespaces/namespaces.yaml` enforces Pod Security
`baseline` rather than `restricted` on that namespace *specifically* because the collector reads
container logs from the host filesystem, and its comment points at this question as the reason the
trade is worth it. What does not exist is a **destination**: the chart's `config:` block names `debug`
as its only logs exporter, which writes a count rather than the records, so there is no backend —
the records are discarded either way, but by a declared exporter rather than an inherited default. Three smaller gaps follow from the same
omission: there is no `file_storage` extension and no `sending_queue`, so the durability argument
above is only partly bought; there is no retention or redaction policy anywhere; and the collector is
deliberately not pinned to the platform pool, on the stated grounds that "their absence is not an
outage" — true of metrics, and considerably less true of the logs you want from the incident that
just consolidated the node out from under it. A collector that collects and discards is worse than
no collector, because its presence reads as a working pipeline. That is the gap, named as what it is.

## Q5 — why run Cluster Autoscaler if you have Karpenter, and when is Karpenter wrong

The premise needs reversing first, because this platform has already made the choice. It runs **EKS
Auto Mode, which is AWS-operated Karpenter** — the same `karpenter.sh/v1` NodePool API, with the
controller, node AMIs, node IAM role, instance profile and interruption queue operated by AWS
([0002](decisions/0002-auto-mode-over-karpenter.md)) — **and** it runs a small tainted managed node
group. So the repository already answers "why both", and the answer generalises to the question as
asked: you keep static capacity because **the admission path must not be scheduled by a decision
that depends on admission succeeding.**

The mechanism is a cycle. With Gatekeeper and Ratify as validating webhooks, no pod is created until
they answer. If their own pods are pending on capacity a provisioner has yet to create, and that
provisioner's work is itself API objects passing through the same admission path, then recovery
depends on which component happens to come up first — which is not a property you want to discover
during a cluster rebuild. `tf/main.tf` breaks it by hand: `node_groups.platform` is three
`m6i.large` on demand in production, tainted `zenith.ai/pool=platform:NoSchedule`, with ArgoCD,
Gatekeeper and Ratify tolerating it. Nothing autoscales it; it exists before any provisioning
decision is made. CoreDNS gets the same treatment from the other side — pinned *off* Auto capacity
with a `nodeAffinity` on `eks.amazonaws.com/compute-type NotIn ["auto"]`, using AWS's own label
rather than one of ours so it survives our labels changing — because a consolidation decision that
can evict cluster DNS is a consolidation decision that can take the cluster out. The cost is paid
openly: the mixture re-requires the `vpc-cni`, `kube-proxy` and CoreDNS add-ons that an
Auto-Mode-only cluster does without, which is why the group stays small.

The other reasons to keep a fixed group or a Cluster Autoscaler alongside a provisioner:

**Capacity you can commit to.** A Savings Plan or a Reserved Instance is a commitment to a shape, and
a provisioner that picks the cheapest of forty instance types will drift off that shape and leave the
commitment unused. Static groups for the committed floor and dynamic provisioning for the peak is a
cost-modelling decision more than a scheduling one. Here the floor is three `m6i.large` — small, but
it is the committable part of the fleet.

**Nodes that carry a control you must set yourself.** Licensing, GPU drivers, Windows, a compliance
AMI, a node agent somebody audits. Auto Mode is the extreme case, and `tf/modules/cluster/README.md`
is explicit about it: the launch templates are AWS's, with no `metadata_options`, no AMI choice and
no `block_device_mappings`, so `http_put_response_hop_limit = 1`, `instance_metadata_tags =
disabled` and encrypted gp3 on both Bottlerocket volumes apply to the managed group **and to nothing
else**. If a control has to live on the node, the node has to be one you launch.

**Migration periods.** Moving from ASGs to a provisioner means both run for a while, with CA scaled
to zero on the groups being drained, because the retreat has to stay available.

**When Karpenter is not a good fit:**

Consolidation churn is the first and biggest. Karpenter's value is that it keeps replacing nodes with
cheaper or better-packed ones; the cost is that pods move, continuously, without an incident to
blame. That is harmful for long-lived stateful pods, in-memory caches that must warm, anything with
an expensive startup, anything with a long drain, and anything whose PodDisruptionBudget is tight
enough that consolidation stalls against it instead of succeeding. This repository's workload is the
easy case — stateless, 128Mi, probes separated by job, `maxUnavailable: 1` chosen in
`base/pdb.yaml` precisely so a drain is never blocked forever — so it tells you nothing about the
hard case, and the hard case is what arrives with the first stateful service.

It is also wrong when capacity must come from a reservation, capacity block or placement group whose
shape the provisioner will not choose; when the cluster is small enough that churn costs more than
bin-packing saves — staging here is one `t3.large`, where there is nothing to consolidate and a fixed
group is simply the right answer; when instance diversity is not available, because a thin regional
menu or a workload constrained to one family removes the mechanism Karpenter uses to be cheap and
available at once; and when node identity or pinning is a requirement, such as a node per tenant or
a node role scoped to one workload.

And the subtle one, which gets underweighted: **a continuously replacing fleet makes "which node was
this pod on, and what else was on it" an archaeology problem.** With 30-day metric retention
(`vmsingle.retentionPeriod: 30d` in `charts/platform/values.yaml`) and — per Q4 — no log destination
at all, a node that existed for forty minutes three weeks ago is not reconstructable from this
platform. That is a direct incident-analysis cost, and it compounds a gap the repository already
records: `tf/modules/cluster/README.md` states that the IMDS hop limit on Auto Mode nodes has never
been read off a running cluster, and that if it is greater than one, the credential escape the
managed group closes is open on the majority of the fleet. Drift turns a per-node assertion into
something you have to keep re-checking rather than something you set once.

**Decision rule.** Dynamic provisioning for everything whose job is to absorb variance. Static
capacity for three things: whatever the cluster needs in order to schedule anything at all, whatever
carries a control that can only be set on the node, and whatever you have already committed to buy.

## Q6 — moving staging to a second cloud

The three biggest changes are **identity, the ingress path, and state/registry/secrets** — in that
order, because each is a place where a guarantee this platform makes is currently expressed as a
cloud API call rather than as a contract.

**1 — Identity and credentials.** Everything rests on GitHub OIDC federated into IAM with four claims
pinned at once (`tf/modules/cicd-identity/main.tf`): `aud = sts.amazonaws.com`, `sub =
repo:ORG/REPO:environment:<env>`, `job_workflow_ref` naming the exact workflow file that defines the
job, and `runner_environment = github-hosted`, with `job_workflow_sha` implemented and defaulted to
null. The second cloud needs its own federation — GCP Workload Identity Federation with an attribute
condition, or an Azure federated credential — and the shapes do not match claim for claim. That
matters more than it looks: the `environment:` pin on `sub` is what turns GitHub's approval gate into
an IAM boundary rather than a setting in a web UI, so whether the second provider can express all
four conditions in one place decides whether the approval gate is still enforced by the cloud. That
is the control [0008](decisions/0008-terraform-runs-only-in-ci.md) stands on, not a porting detail.
Then there are two sets of per-environment roles to keep in step, and the permissions boundary simply
does not port — GCP has no permissions boundary, and its nearest equivalents (org policy, deny
policies) are a different mechanism with different failure modes, so the
`iam:CreateRole`-conditioned-on-boundary pattern that `cicd-identity` uses to make an unbounded role
impossible has to be rebuilt from different parts. Pod identity changes too: IRSA here, Workload
Identity there, which rewrites `charts/platform/templates/workload-serviceaccount.yaml` and the
implicit controller identity that `overlays/*/secretstore.yaml` deliberately relies on.

**2 — The edge and the ingress path.** Cloudflare for SaaS **stays**: merchant custom hostnames are
the product requirement (`local.merchants` in `tf/main.tf`, rendered as `checkout.<domain>`), and
keeping one edge is what keeps one TLS posture, one WAF and one rate limit over two clouds. Everything
from the origin inwards is cloud-specific. `ingressClassName: eks-auto-alb` and the entire annotation
block in `gitops/apps/checkout/base/ingress.yaml` — `listen-ports`, `scheme`, `ssl-policy`,
`target-type: ip`, `healthcheck-*`, `deregistration_delay.timeout_seconds`, `group.name` — is ALB
vocabulary with no equivalent keys anywhere else, and several of them are load-bearing rather than
cosmetic: `target-type: ip` is what makes the target group's health reflect pod readiness, which is
what makes the service's drain actually remove the target. Certificate discovery from the hosts in
the rules is an ACM behaviour, deliberately used to keep an account id out of the repository. The
origin lock is Cloudflare Authenticated Origin Pulls plus Cloudflare's published ranges applied to an
AWS security group. So this is where "HTTPS everywhere, one way in" quietly becomes two
implementations — and the honest consequence is that the exposure the README already calls the largest
in the design, an internet-facing origin reachable directly, now exists twice, in two shapes, and has
to be closed twice.

**3 — State, registry and secrets.** The S3 backend with Object Lock and versioning in the
environment's own account ([0004](decisions/0004-state-in-each-account.md)) becomes a GCS bucket with
a retention policy, whose lock semantics are not the same object-version model — and the deny boundary
covering `s3:DeleteObjectVersion` and every bucket-configuration action on `*-tfstate-*` has no
one-to-one translation, so the property "a compromised account cannot rewrite the record of what it
is" has to be re-argued rather than re-expressed. A registry per account
([0005](decisions/0005-registry-per-account.md)) becomes Artifact Registry, and this is the one that
decides whether the platform's central promise survives: promotion by digest keeps working **only if
the image is pushed to both registries and the digest is asserted equal in both**. That is a real
pipeline step, not an assumption: the manifest must be *moved* rather than rebuilt, because a rebuild
produces different bytes and therefore a different digest, and both the cosign verification in
`deploy.yml` and Ratify's admission check are keyed to the digest. The pipeline already works this
way — `.github/actions/ecr-session` installs a pinned `crane` for exactly this reason, and
`deploy.yml` pushes the OCI layout with it and then re-reads `crane digest` to confirm the digest in
the target registry rather than assuming it. A second registry is one more destination for that same
step, and one more assertion that the two digests match. Secrets Manager plus External Secrets is
the easiest of the three: External Secrets has a GCP provider, so the `ExternalSecret` survives and
the
`SecretStore` is rewritten — but the deliberate absence of an `auth` block, which relies on the
controller's own IRSA role trusting exactly one service account, becomes a different assertion with a
different blast radius and needs re-checking rather than translating.

**What stays identical, and why that is the point.** The **image digest** — content-addressed, so it
is literally the same bytes under the same name in both clouds, which is the argument 0005 already
makes and the one thing that makes any of this coherent. The Kubernetes manifests:
`gitops/apps/checkout/base/` unchanged, the overlays minus the ingress annotations, the app-of-apps
and the three `AppProject`s in `charts/platform/`, the `ApplicationSet` and its tier list. The
`Rollout`, its canary steps and its `AnalysisTemplate` — those are PromQL against VictoriaMetrics
running inside the cluster, which does not care whose cluster it is. The promotion flow end to end:
`ci.yml` into `deploy.yml` per environment, the GitHub Environment approval, the SSM pause switch, the
health gate's three phases, `known-good.json`, and `rollback.sh`. The SLO rules in
`gitops/platform/observability/slo-rules.yaml` and the alerts built on them. The whole of `policy/` —
digest-only images, allowed registries (one list entry to add), signature verification, resource
requirements, ownership labels. Everything above the cloud API, which is most of the platform by line
count and nearly all of it by behaviour.

**Then the part that is easy to overclaim.** Terraform gives you one language, not one configuration.
A provider is a binding to an API, and `aws_eks_cluster` has no GKE counterpart, so `tf/modules/*` do
not port — they are reimplemented. What makes that affordable is exactly the pattern in
[0006](decisions/0006-interface-wrapper-modules.md): the root passes `name`, `vpc_cidr`,
`single_nat_gateway`, `flow_logs`, `node_groups`, `waf_enabled` — platform vocabulary, never upstream
or cloud vocabulary — and `tf/main.tf` holds no resources at all. A second implementation of
`modules/network` and `modules/cluster` behind the same `variables.tf` is a module swap, not a rewrite
of the stack. That is the strongest argument the interface-wrapper decision has, and it is stronger
than the one 0006 makes for itself, which is only about swapping `terraform-aws-eks` for hand-written
resources. Where it genuinely breaks is the part that was never portable:
[0001](decisions/0001-one-stack-env-from-credentials.md) derives the environment from
`data.aws_caller_identity.current.account_id`, an STS call. A second cloud needs a second channel with
the same property — the credential you hold **is** the environment — and a GCP project number read
from the metadata server or from ADC is the equivalent. What must not happen is reintroducing a
variable, because a variable is the assertion 0001 exists to refuse.

**And the failure this invites, which is why I would push back on the premise.** The claim in this
repository's second paragraph is that there is one stack and two accounts "so staging mirrors
production by construction rather than by review discipline". Staging on a different cloud ends that.
It stops being a parity test and becomes a second platform that happens to run the same containers,
and the first thing lost is the thing the design is for: a rehearsal of a production change.
Everything cloud-specific — the ALB's behaviour under a canary, the IAM boundary, the NAT path, Auto
Mode's node replacement cadence, certificate issuance — would then be exercised for the first time in
production, which is precisely the arrangement the single stack exists to prevent. If the goal is
portability insurance, buy it without giving up parity: a **third** environment on the second cloud,
small, running the same digest and the same manifests, proves the contract holds and is not the thing
production is rehearsed in — and staging stays where production is. If the goal is actually cost, or
leverage in a vendor negotiation, then say so, because the answer is a different one and it probably
is not staging.

## Before trusting any of this

Nothing in this repository has been executed, so every mechanism named above comes from reading code
and documentation. These are predictions about failure modes, and the specific things I would check
first are:

- **Q1.** `kubectl get networkpolicy -A` (expected: nothing), the node subnets' route table
  associations, `kubectl set env daemonset/aws-node -n kube-system --list | grep SNAT`, and the
  two-curl IMDS discriminator. Then read the Auto Mode nodes' `MetadataOptions` with the command in
  `tf/modules/cluster/README.md`, because the hop-limit claim decides whether the IMDS case applies to
  the majority of the fleet or to the minority.
- **Q2.** That neither account has a peering connection, a transit gateway attachment or a propagated
  route to the other — `describe-vpc-peering-connections` and `describe-transit-gateway-attachments`
  in both. "The problem does not arise" is a claim about the absence of resources, and absence is the
  one thing a plan does not show you.
- **Q3.** All of it, since the database does not exist. The first thing to establish is where a
  migration actually runs given 0009's no-private-network constraint, and what lock each statement
  takes against a production-sized table rather than an empty one.
- **Q4.** Whether the OTel collector's logs pipeline has any exporter on a live install: render the
  collector's ConfigMap and read it. Whether the chart's default is to drop or to write to the
  collector's own stdout matters, because the second is a feedback loop on a DaemonSet whose logs are
  also being collected.
- **Q5.** Auto Mode's consolidation behaviour against this workload's PDB and zone spread, and
  whether every admission component the chart installs actually tolerates the platform pool's taint
  in the versions pinned — a missing toleration reproduces the cycle the node group exists to break.
- **Q6.** Nothing, until one module has been reimplemented on a second cloud and the exercise has
  shown which `variables.tf` assumptions were AWS-shaped without saying so. That is the only honest
  test of the claim that the interface survives.
