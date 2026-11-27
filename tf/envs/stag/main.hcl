# Backend configuration for staging. See envs/main/main.hcl for the reasoning;
# the only differences are the state key and the per-environment role.
bucket       = "zenith-tfstate-eu-central-1"
key          = "platform/staging/terraform.tfstate"
region       = "eu-central-1"
encrypt      = true
kms_key_id   = "arn:aws:kms:eu-central-1:100000000001:alias/zenith-tfstate"
use_lockfile = true

assume_role = {
  role_arn     = "arn:aws:iam::100000000001:role/zenith-tfstate-staging"
  session_name = "terraform-staging"
}
