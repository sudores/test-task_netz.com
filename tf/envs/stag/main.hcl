# Backend configuration for staging. See envs/main/main.hcl for the reasoning;
# the only difference is the account the bucket lives in.
bucket       = "zenith-ai-tmp-tfstate-843079023036-us-east-1-an" # PLACEHOLDER account id
key          = "platform/terraform.tfstate"
region       = "eu-central-1"
encrypt      = false
kms_key_id   = "alias/zenith-tfstate"
use_lockfile = true
