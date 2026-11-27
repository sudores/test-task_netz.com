# `tf/s3_state/` — the one stack a human runs

Everything else in this repo is applied by CI. This directory is the exception,
and the reason is a hard ordering problem rather than convenience: CI
authenticates with an OIDC role, keeps its state in an S3 bucket, and locks that
state with a role in the state account. None of those exist before the first
apply. Something has to go first.

## What it creates

The contents of the state account: the state bucket (versioned, SSE-KMS with a
customer-managed key, object-locked in GOVERNANCE mode, public access blocked,
access-logged), its log bucket, and **one role per environment** scoped to that
environment's key prefix and trusted only by that environment's Terraform exec
role.

## How to run it, once

```bash
cd tf/s3_state
export AWS_REGION=eu-central-1
# credentials for the STATE account, used by a human, for this one operation
terraform init
terraform plan -out=bootstrap.tfplan
terraform apply bootstrap.tfplan
```

Then copy the three outputs into `tf/envs/main/main.hcl` and
`tf/envs/stag/main.hcl` — `bucket`, `kms_key_id`, `assume_role.role_arn`.

## Then move its state off the laptop

This stack's own state starts in `bootstrap.tfstate` on local disk, which is not
where the keys to the state account should live. Once the bucket exists, move it
in:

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

Changes to the state account (a new environment, a rotated key, a tightened
policy) are applied the same way: by a human, with state-account credentials.
There is no pipeline for this directory on purpose — a pipeline that can rewrite
the state account's trust policies is a pipeline that can grant itself every
environment.
