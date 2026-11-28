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
Plan: 138 to add, 0 to change, 0 to destroy.
```

followed by four errors, in two classes.

### The two-phase stack — 3 × `Invalid count argument`

```
on .terraform/modules/cluster.eks/modules/eks-managed-node-group/main.tf line 2,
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
138 resources with no `Cycle:` error anywhere in the output. The
`TF_WORKSPACE` fallback designed in that record is not needed and is not shipped.

The run also confirmed, as a side effect, that environment identity resolves
from credentials as designed: `data.aws_caller_identity.current` returned the
staging account and every `[local.env]` lookup resolved against `stag`.

## There is no `main.plan.txt`, and why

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
