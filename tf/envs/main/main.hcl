# Backend configuration for production. Supplied at init time:
#
#   terraform -chdir=tf init -reconfigure -lockfile=readonly \
#     -backend-config=envs/main/main.hcl
#
# This file carries ONE thing: where state lives. It deliberately says nothing
# about which environment this is -- the stack derives that from the credentials
# in use (tf/main.tf).
#
# The two are bound without any configuration: the bucket lives in production's
# own account, so staging credentials cannot reach it. Point this file at the
# wrong credentials and init fails on AccessDenied, before a single resource is
# read. There is no assume_role here for the same reason -- the exec role is
# already in the account that owns this bucket.
#
# Values come from `terraform output backend_config` in tf/s3_state, run against
# this account. The bucket name embeds the account id, which is what makes it
# globally unique and what makes a copy-paste error obvious.
bucket       = "zenith-tfstate-200000000002-eu-central-1" # PLACEHOLDER account id
key          = "platform/terraform.tfstate"
region       = "eu-central-1"
encrypt      = true
kms_key_id   = "alias/zenith-tfstate"
use_lockfile = true
