# ---------------------------------------------------------------------------
# Partial backend configuration. Every value that differs per environment is
# supplied at init time:
#
#   terraform -chdir=tf init -reconfigure -lockfile=readonly \
#     -backend-config=envs/main/main.hcl
#
# The block is empty on purpose and cannot be otherwise: backend configuration
# accepts no interpolation at all -- no variables, no locals, no module outputs.
# That single grammar rule is why this repo has one stack re-initialised per
# environment rather than a root module per environment, and why environment
# identity is derived from credentials instead of being passed in (see
# main.tf). State lives in a dedicated state account; the bucket policy
# scopes each env's role to its own key prefix, including the .tflock object.
#
# Locking is S3-native (`use_lockfile` in the env files). There is no DynamoDB
# table: `dynamodb_table` has been deprecated since Terraform 1.11.
#
# NEVER pass -migrate-state or -force-copy. With one root and per-env backends
# they would copy one environment's state onto the other environment's key.
# Neither flag appears anywhere in this repo, and CI does not accept them.
# ---------------------------------------------------------------------------
terraform {
  backend "s3" {}
}
