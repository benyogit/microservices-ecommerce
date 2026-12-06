terraform {
  required_version = ">= 1.9.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }

  # No backend block here, deliberately: this config creates the S3
  # bucket/DynamoDB table that ephemeral/ stores its state in, so it has
  # nowhere else to put its own state. It uses local state (committed
  # nowhere — see ../.gitignore) and is applied by hand, rarely. See
  # ../README.md for the full bootstrap sequence.
}

provider "aws" {
  region = var.aws_region
}
