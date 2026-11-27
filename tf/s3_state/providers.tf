# Runs against the state account, with credentials a human supplies once.
# Region comes from AWS_REGION, like everywhere else in this repo.
provider "aws" {
  default_tags {
    tags = {
      Project   = "zenith"
      Stack     = "bootstrap"
      ManagedBy = "terraform"
    }
  }
}
