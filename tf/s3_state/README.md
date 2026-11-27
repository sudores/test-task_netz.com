# `tf/s3_state/` — the one stack a human runs, once per account

Everything else in this repo is applied by CI. This directory is the exception,
and the reason is a hard ordering problem rather than convenience: CI
authenticates with an OIDC role and keeps its state in an S3 bucket. Neither
exists before the first apply. Something has to go first.

## What it creates

This account's Terraform state: the bucket (versioned, SSE-KMS with a
customer-managed key, object-locked in GOVERNANCE mode, public access blocked,
access-logged) and its log bucket.

No roles, and no cross-account anything. State lives in the account it describes
(`docs/decisions/0004-state-in-each-account.md`), so the Terraform exec role is
already in the right account and the backend needs no `assume_role`.

This is a root rather than a module on purpose: it is composed with nothing, and
packaging a one-shot bootstrap as a module would invite someone to call it from
the platform stack — which is the cycle it exists to break. Its knobs are
`locals` at the top of `main.tf`, like everywhere else in this repository.

Nothing here is environment-specific, which is the point: the bucket name is
derived from the account id and region, so this stack does not need to know
which environment it is running against. Run it twice with different
credentials and you get two independent state buckets that cannot reach each
other.

## How to run it, once

```bash
cd tf/s3_state
export AWS_REGION=eu-central-1

# once with PRODUCTION credentials, then again with STAGING credentials
terraform init
terraform plan -out=bootstrap.tfplan
terraform apply bootstrap.tfplan
terraform output -raw backend_config
```

`backend_config` prints the finished contents of that environment's backend
file, ready to paste into `tf/envs/main/main.hcl` or `tf/envs/stag/main.hcl` --
because the alternative is someone retyping a bucket name into a file that
accepts no interpolation and cannot be validated.

Each run keeps its own local state file, so use a separate working copy (or
move `bootstrap.tfstate` aside) between the two accounts.

## Then move its state off the laptop

This stack's own state starts in `bootstrap.tfstate` on local disk, which is not
where the description of an account's state bucket should live. Once the bucket
exists, move it in:

```bash
# add a backend "s3" block pointing at platform/s3_state/terraform.tfstate
terraform init -migrate-state
```

**This is the one legitimate `-migrate-state` in the repository.** Everywhere
else it is forbidden, because with one platform stack and per-environment
backend files it would copy one environment's state onto another's key. Here it
is a genuine, deliberate, one-time move of a single state file between
backends, performed by a human who is watching the prompt.

Afterwards, `bootstrap.tfstate` is deleted from disk, and the file is covered by
`.gitignore` either way.

## Re-running it later

Changes to an account's state configuration (a rotated key, a tightened policy,
populating the break-glass fence) are applied the same way: by a human, with
that account's credentials. There is no pipeline for this directory on purpose
— a pipeline that can rewrite the bucket policy protecting its own state is a
pipeline that can erase the record of what it did.

The `allowed_principal_arns` local in `main.tf` is the one thing worth a second
apply: leave it empty on the first run, then populate it with the exec role and
a break-glass role once the exec role exists. Setting it beforehand locks the
bucket against the pipeline that needs it.
