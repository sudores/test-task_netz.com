# Runs against one environment account, with credentials a human supplies once.
# Region comes from AWS_REGION, like everywhere else in this repo. Which
# environment this is does not appear anywhere: the credentials decide, and the
# bucket name is derived from the account they belong to.
provider "aws" {
  default_tags {
    tags = {
      Project   = "zenith"
      Stack     = "bootstrap"
      ManagedBy = "terraform"
    }
  }
}
