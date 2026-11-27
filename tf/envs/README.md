# `tf/envs/` — backend configuration, not root modules

These directories hold one file each: the S3 backend configuration for that
environment. There is no `main.tf` here, and that is the design.

## Why there is no root module per environment

The brief's suggested layout is `envs/{staging,prod}` as two root modules. That
duplicates the whole stack per environment and then relies on review discipline
to keep the copies honest — which is exactly how staging stops resembling
production. Instead there is **one** stack in `terraform/`, re-initialised
against a different backend file:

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
