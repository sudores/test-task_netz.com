terraform {
  required_version = "= 1.11.4"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }
  }

  # Deliberately a local backend. This stack creates the bucket every other
  # stack stores state in, so it cannot store its own state there on the first
  # run. See README.md in this directory for what happens to that state
  # afterwards -- it is the one place in this repo where -migrate-state is the
  # correct command rather than a footgun.
  backend "local" {
    path = "bootstrap.tfstate"
  }
}
