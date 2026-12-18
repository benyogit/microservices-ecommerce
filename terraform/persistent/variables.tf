variable "aws_region" {
  description = "Region for the state backend, lock table, and ECR repositories."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Prefix used to name every resource this config creates."
  type        = string
  default     = "microservices-ecommerce"
}

variable "service_names" {
  description = "One ECR repository is created per entry — the services whose images get pushed from CI/local builds."
  type        = list(string)
  default     = ["catalogue-service", "cart-service", "chatbot-service"]
}

variable "environment" {
  description = "Must match ephemeral/'s environment, since it's used to derive the EKS cluster's ARN for the CI role's permissions below."
  type        = string
  default     = "dev"
}

variable "github_repository" {
  description = "\"owner/repo\" allowed to assume the PR-cleanup CI role, enforced via the OIDC token's `sub` claim — not just anyone who finds the role ARN."
  type        = string
  default     = "benyogit/microservices-ecommerce"
}

variable "github_default_branch" {
  description = "Scopes the infra-lifecycle CI role's trust policy — a workflow_dispatch run (rebuild-cluster.yml) against this branch presents an OIDC `sub` claim tied to it, not to a PR."
  type        = string
  default     = "main"
}
