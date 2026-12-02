terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Deliberately empty: the bucket/table come from persistent/'s output,
  # and this config can't reference another root's state directly — pass
  # them at `terraform init -backend-config=...` time instead. Run
  # ../scripts/ephemeral-init.sh rather than filling this in by hand.
  backend "s3" {}
}

provider "aws" {
  region = var.aws_region
}
