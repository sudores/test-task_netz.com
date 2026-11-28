terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # A range, not an exact pin: this is a module, and the range states what
      # it is compatible with. The root pins the exact version and commits the
      # lock file with hashes, which is the correct division of labour.
      version = ">= 6.0.0, < 7.0.0"
    }
  }
}
