# BUG 4 fix: the module as supplied declared no provider requirements at all, so
# it silently inherited whatever major version the calling configuration happened
# to resolve. That is how a module that "worked" starts creating different
# resources after an unrelated `terraform init -upgrade` elsewhere in the repo.
terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.80.0, < 6.0.0"
    }
  }
}
