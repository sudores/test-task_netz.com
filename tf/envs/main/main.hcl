# Backend configuration for production. Supplied at init time:
#
#   terraform -chdir=tf init -reconfigure -lockfile=readonly \
#     -backend-config=envs/main/main.hcl
#
# This file carries ONE thing: where state lives. It deliberately says nothing
# about which environment this is -- the stack derives that from the credentials
# in use (tf/main.tf). The binding between the two is enforced in
# IAM: the role below may only touch keys under platform/prod/, and its trust
# policy only accepts production's exec role.
bucket       = "zenith-tfstate-eu-central-1"
key          = "platform/prod/terraform.tfstate"
region       = "eu-central-1"
encrypt      = true
kms_key_id   = "arn:aws:kms:eu-central-1:100000000001:alias/zenith-tfstate"
use_lockfile = true

assume_role = {
  role_arn     = "arn:aws:iam::100000000001:role/zenith-tfstate-prod"
  session_name = "terraform-prod"
}
