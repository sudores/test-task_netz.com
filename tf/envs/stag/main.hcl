# Backend configuration for staging. See envs/main/main.hcl for the reasoning;
# the only difference is the account the bucket lives in.
bucket       = "zenith-tfstate-300000000003-eu-central-1" # PLACEHOLDER account id
key          = "platform/terraform.tfstate"
region       = "eu-central-1"
encrypt      = true
kms_key_id   = "alias/zenith-tfstate"
use_lockfile = true
