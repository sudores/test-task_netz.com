# `tf/envs/` — backend configuration, not root modules

These directories hold one file each: the S3 backend configuration for that
environment. There is no `main.tf` here, and that is the design.

## Why there is no root module per environment

The brief's suggested layout is `envs/{staging,prod}` as two root modules. That
duplicates the whole stack per environment and then relies on review discipline
to keep the copies honest — which is exactly how staging stops resembling
production. Instead there is **one** stack in `tf/`, re-initialised against a
different backend file:

```bash
# production
terraform -chdir=tf init -reconfigure -lockfile=readonly \
  -backend-config=envs/main/main.hcl

# staging
terraform -chdir=tf init -reconfigure -lockfile=readonly \
  -backend-config=envs/stag/main.hcl
```

One code path serves both accounts, so **staging mirrors production by
construction**. The only differences that exist are the ones declared in
`tf/main.tf` — `waf_enabled = false`, smaller node shapes, fewer zones. Each
of those sits at the module call it affects, as a two-entry map, so the delta
between environments is readable without opening a single module.

## Why these files contain no environment name

Backend configuration is invisible to the Terraform configuration: there is no
`terraform.backend.*` reference, by design. So this file cannot tell the stack
which environment it is, and nothing here tries to. The stack derives its
identity from the credentials it is running with (`tf/main.tf`).

The two channels are bound together in IAM rather than by convention:

| Channel | What enforces it |
| --- | --- |
| State location (this file) | the bucket lives in that environment's own account, so another environment's credentials cannot reach it at all |
| Credentials (the OIDC role) | the role exists only in its own account, and its trust policy pins the repository, the GitHub Environment and the workflow file |
| State contents | a `terraform_data` tripwire in `modules/guardrails` keyed on the derived environment, with `prevent_destroy` |

Cross-wire a backend file with the wrong credentials and the run fails at
`init` on AccessDenied — before a single resource is read. Note what is *not*
in that table: no trust policy to write, no prefix condition to maintain. The
binding is a property of where the bucket lives, which is the main reason for
[0004](../../docs/decisions/0004-state-in-each-account.md).

## Never pass `-migrate-state` or `-force-copy`

With one root and per-environment backends, those flags do not "fix" a backend
mismatch: they **copy one environment's state onto the other environment's
key**. Neither flag appears anywhere in this repo and CI does not accept them.
`-reconfigure` is always correct here, because switching environments is never
a state migration.

The single legitimate exception is the one-time bootstrap described in
`tf/s3_state/README.md`, performed by a human against each account before CI
exists.

## Why the environments are `main` and `stag`

These are the environment names, not just directory names, and that is the
point: the backend directory, the state key, `local.env`, `local.name` and the
GitHub Environment are all the same two strings. Production is `main` and
staging is `stag`, in `tf/envs/`, in `local.accounts`, in every `[local.env]`
map, in `zenith-main`/`zenith-stag`, in `gitops/apps/checkout/overlays/`, and in
the `environment:` a workflow job declares.

They were not always. The stack used `prod`/`staging` while these directories
used `main`/`stag`, so a reader held a mapping in their head at exactly the
moment a mistake is expensive — and the mapping was not cosmetic. `local.env` is
load-bearing in three ways at once:

| It is | So a mismatch means |
| --- | --- |
| the key every `[local.env]` map is written against | the lookup fails and the run stops — loud, and the best of the three |
| a component of `local.name` | resource names and the SSM pause-switch path diverge from what the pipeline reads, so `deploy.yml` looks for a parameter nobody created |
| the environment in the deploy role's trust policy, `repo:<repo>:environment:<env>` | **the role cannot be assumed at all.** The token's `sub` carries whatever the job declared; the trust policy demands whatever Terraform interpolated |

The third is the one that justifies the churn of renaming. It is not a
configuration error that surfaces as a diff — it is an `AssumeRoleWithWebIdentity`
failure in a pipeline whose credentials have never worked, which reads as an OIDC
or a permissions problem rather than as a naming one.

So the names are deliberately unimaginative and deliberately identical
everywhere. `main` reads oddly for an environment — it is a branch name in most
repositories — and that is the accepted cost of having exactly one string per
environment instead of two that must be kept in agreement by review.

Renaming again is a state-key migration, which is the one operation this layout
refuses to make casual (see the section above), so it should be the last time.
