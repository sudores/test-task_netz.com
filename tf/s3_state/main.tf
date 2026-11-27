# ---------------------------------------------------------------------------
# One-time bootstrap of the state account.
#
# This is the only root in the repo besides tf/, and the only Terraform a
# human ever runs. The justification is narrow and, I think, unavoidable: CI
# authenticates through an OIDC role whose state lives in a bucket that does not
# exist yet. Something has to create the bucket and the per-environment state
# roles before the pipeline can run at all.
#
# After this has been applied once, nothing here runs again: the platform stack
# in tf/ owns everything else, through CI.
#
# NOTE ON DUPLICATION. The three facts below -- state bucket name, environment
# account ids, exec role names -- also appear in tf/main.tf and in
# tf/envs/*/main.hcl. That is forced: backend configuration accepts no
# interpolation, so the bucket name must be literal text in the backend files.
# Rather than pretend otherwise, CI asserts the copies agree (see the
# consistency job in .github/workflows/terraform.yml), which turns an invisible
# drift into a failed pipeline.
# ---------------------------------------------------------------------------

locals {
  state_bucket = "zenith-tfstate-eu-central-1"
  log_bucket   = "zenith-tfstate-logs-eu-central-1"

  envs = {
    prod = {
      account_id     = "200000000002" # PLACEHOLDER, matches tf/main.tf
      exec_role_name = "zenith-prod-terraform-exec"
    }

    staging = {
      account_id     = "300000000003" # PLACEHOLDER, matches tf/main.tf
      exec_role_name = "zenith-staging-terraform-exec"
    }
  }
}

module "tfstate" {
  source = "../modules/tfstate"

  bucket_name     = local.state_bucket
  log_bucket_name = local.log_bucket
  envs            = local.envs

  # Break-glass: the state-account administrator role. With this set, the bucket
  # policy denies every principal that is neither a per-env state role nor one of
  # these. Left empty, that deny is not written at all -- an empty allow-list
  # must never mean "nobody".
  admin_principal_arns = []

  object_lock_retention_days        = 7
  noncurrent_version_retention_days = 90

  tags = {
    Component = "tfstate"
  }
}
