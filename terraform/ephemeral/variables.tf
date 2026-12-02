variable "aws_region" {
  description = "Must match the region persistent/ was applied in."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  type    = string
  default = "microservices-ecommerce"
}

variable "environment" {
  type    = string
  default = "dev"
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
}

variable "kubernetes_version" {
  description = "EKS cluster version. Defaults to AWS's current default version."
  type        = string
  default     = "1.37"
}

variable "node_instance_type" {
  description = "Single instance type for the default managed node group — kept simple since this group is rebuilt from scratch every cycle, not scaled or diversified over time."
  type        = string
  default     = "t3.medium"
}

variable "node_min_size" {
  type    = number
  default = 1
}

variable "node_max_size" {
  type    = number
  default = 3
}

variable "node_desired_size" {
  type    = number
  default = 2
}
