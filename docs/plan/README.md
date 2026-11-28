# Plan output

`stag.plan.txt` is a real `terraform plan`, run against the staging account on
2026-11-28. It does not complete. Both reasons are structural and both were
predicted in writing before the run, which is the useful part — but it is a
partial artifact and is labelled as one.

## How it was produced

```bash
terraform -chdir=tf init -reconfigure -lockfile=readonly \
  -backend-config=envs/stag/main.hcl
terraform -chdir=tf plan -input=false -lock=false
```

With credentials for the account `local.accounts` maps to `stag`, and
`AWS_REGION=eu-central-1`. `-lock=false` because nothing else was running and a
read-only plan does not need to take the state lock; `plan` never writes state.

## What it shows

```
Plan: 149 to add, 0 to change, 0 to destroy.
```

followed by four errors, in two classes.

### The two-phase stack — 3 × `Invalid count argument`

```
on .terraform/modules/eks.eks/modules/eks-managed-node-group/main.tf line 2,
in data "aws_partition" "current":
   2:   count = var.create && var.partition == "" ? 1 : 0

The "count" value depends on resource attributes that cannot be determined
until apply, so Terraform cannot predict how many instances will be created.
```

Upstream's node-group module decides how many `aws_partition`,
`aws_caller_identity` and `aws_iam_policy_document` reads to perform from values
that do not exist until the cluster does. Terraform refuses to guess, which is
correct. Its own suggested remedy — `-target` the resources the count depends on
— is the two-phase apply [`tf/README.md`](../../tf/README.md) describes, so this
error is the documented design cost appearing exactly where the document says it
will.

**This cannot be made to go away by a single plan.** It needs a real
`apply -target=module.cluster` first, and nothing in this repository has been
applied.

### One bootstrap dependency — `reading KMS Alias (alias/zenith-cloudtrail): empty result`

```
with module.detection.data.aws_kms_alias.evidence,
on modules/detection/main.tf line 45
```

The CloudTrail evidence bucket's key is created by `tf/s3_state`, the bootstrap
root a human applies once per account, deliberately outside the pipeline — a
boundary is not managed by the thing it bounds
([0010](../decisions/0010-organization-scps-out-of-scope.md)). That root has
never been applied in this account, so the alias does not exist and the data
source has nothing to read.

Also structural, and in the right direction: the stack fails rather than
creating a trail with no key.

## What it settled that was genuinely open

[0003](../decisions/0003-default-tags-via-alias.md) was recorded as **pending
verification**. The concern was concrete: `default_tags` is built from
`data.aws_caller_identity`, which the `aws` provider must read, so the provider
appears to depend on its own data source. The claim was that the cycle is per
provider *configuration* rather than per provider *type*, and that an aliased
identity provider therefore breaks it — but Terraform cycle-checks before
executing anything, so the only way to know was to run it.

**It is acyclic.** The plan reads every data source, builds a graph and reports
149 resources with no `Cycle:` error anywhere in the output. The
`TF_WORKSPACE` fallback designed in that record is not needed and is not shipped.

The run also confirmed, as a side effect, that environment identity resolves
from credentials as designed: `data.aws_caller_identity.current` returned the
staging account and every `[local.env]` lookup resolved against `stag`.

## `main.render.plan.txt` — production's shape, not a production plan

**Read the name.** This is production's *configuration* rendered against the
staging account, produced by temporarily mapping that account to `main` in
`local.accounts`. It is not a plan of production and **must never be applied**:
every ARN in it names account `843079023036`, so applying it would build
production-sized infrastructure in the staging account.

The override was reverted immediately and is not in the repository. State was
written nowhere — `plan` writes none, and `init` used a throwaway key
(`platform/main-render.tfstate`) so staging's own state object was never opened.

```
Plan: 167 to add, 0 to change, 0 to destroy.
```

against staging's 149, with the same four structural errors — the two-phase
`count` problem and the missing CloudTrail key are properties of the stack, not
of the environment.

### What it is actually good for

The register claims staging mirrors production by construction, because both
come from one code path and the only differences are the ones `tf/main.tf`
declares. That is a claim about code, and this is the first time it has been
*measured*. Diffing the two plans' resource addresses:

**Only in production — ten addresses, every one a declared switch:**

| Resource | Switch |
| --- | --- |
| `module.edge.cloudflare_ruleset.waf` | `waf_enabled = local.env == "main"` |
| `module.vpc.aws_vpc_endpoint.ecr`, `aws_security_group.endpoints`, `aws_vpc_security_group_ingress_rule.endpoints_https` | `private_registry_endpoints = local.env == "main"` |
| `module.vpc.module.vpc.aws_flow_log.this`, its log group, and the flow-log IAM role, policy, attachment and policy document | `flow_logs = local.env == "main"` |

**Only in staging: nothing.** Staging is a strict subset of production. There is
no resource that exists in one environment because somebody edited one copy of a
duplicated root module and not the other, which is the failure mode
[`tf/envs/README.md`](../../tf/envs/README.md) gives as the reason there is one
root rather than two.

The remaining count difference — 10 addresses but 18 resources — is the
per-environment sizing, also declared: three NAT gateways and three EIPs against
staging's one (`single_nat_gateway = local.env != "main"`), and two ECR
endpoints against none.

So the parity argument survives contact with a real graph. That is worth more
than the 156 itself.

## There is no true `main.plan.txt`, and why

The same plan was attempted for production and cannot run. Recorded here rather
than left as an absence, because the absence looks like an omission and is not:

```
terraform -chdir=tf init -reconfigure -lockfile=readonly \
  -backend-config=envs/main/main.hcl

Error: Failed to get existing workspaces: S3 bucket
"zenith-tfstate-200000000002-eu-central-1" does not exist.
```

Two independent reasons, and neither is fixable from this machine:

1. **There is one AWS account available, and `local.accounts` maps it to
   `stag`.** Environment identity is derived from the credentials
   ([0001](../decisions/0001-one-stack-env-from-credentials.md)), so running
   with these credentials produces a `stag` plan whatever backend file is
   passed — pointing them at production's backend does not make a production
   plan, it makes a cross-wired one.
2. **Production's account id in `local.accounts` is still the placeholder
   `200000000002`**, so its state bucket — which lives in production's own
   account by design ([0004](../decisions/0004-state-in-each-account.md)) —
   does not exist to be read.

The failure above is worth having for its own sake, though, because it is the
first time the state-per-account interlock has been exercised rather than
asserted. The run stops at `init`, on the backend, **before a single resource or
data source is read**. That is the property [0004](../decisions/0004-state-in-each-account.md)
claims and the reason that record prefers a bucket per account over a shared one
with prefix conditions: the binding between an environment's state and its
credentials is a fact about where the bucket lives, not a policy somebody has to
maintain correctly.

In a real two-account estate the same attempt fails as `AccessDenied` rather
than `NoSuchBucket` — different error, same guarantee, and still before
anything is read.

To produce `main.plan.txt`: real credentials for a second account, that account
id in `local.accounts`, and `tf/s3_state` applied there to create the bucket and
the CloudTrail key.

## One defect this found in the repository

Before the zone id was corrected, the plan failed three further times:

```
Attribute zone_id value must be a 32-character hexadecimal string, got:
cf11111111111111111111111111111111
```

The placeholder was 34 characters — `cf` and thirty-two `1`s — so it could never
have satisfied the Cloudflare provider whatever credentials were supplied. No
gate in the repository had an opinion about it, because the provider enforces
the shape itself, at plan time, per resource. It therefore presented as three
identical errors several hundred resources into a plan rather than as one error
naming the variable.

`modules/edge/variables.tf` now validates it, so it fails at `validate` with no
credentials and no network. That is the only way this class of defect gets
caught in a repository whose plans need an account.
