# Backend configuration for staging. See envs/main/main.hcl for the reasoning;
# the only difference is the account the bucket lives in.
bucket       = "zenith-ai-tmp-tfstate-843079023036-us-east-1-an" # PLACEHOLDER account id
key          = "platform/terraform.tfstate"
region       = "us-east-1"
encrypt      = true
# No kms_key_id: this bucket enforces SSE-S3 (AES256) by default, so
# requesting SSE-KMS with an alias that does not exist in the account would
# fail on the first state write rather than at init.
use_lockfile = true
