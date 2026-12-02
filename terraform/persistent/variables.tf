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
  default     = ["catalogue-service", "cart-service"]
}
