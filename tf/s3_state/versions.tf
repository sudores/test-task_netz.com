terraform {
  required_version = "= 1.11.4"

  required_providers {
    # Kept identical to the pin in ../versions.tf. This root composes no public
    # modules, so nothing here forced the move off 5.100.0 -- but two aws majors
    # in one repository means the ranges in ../modules/*/versions.tf no longer
    # describe every root that reads them, and the two lock files would hash two
    # different providers. Since this root has never been applied there is no
    # state a major bump could disturb, so the cheap moment to keep them equal
    # is now.
    aws = {
      source  = "hashicorp/aws"
      version = "= 6.74.0"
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
