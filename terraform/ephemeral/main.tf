locals {
  cluster_name = "${var.project_name}-${var.environment}"

  tags = {
    Project     = var.project_name
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# Looked up by name rather than via a remote-state data source: they're
# in persistent/'s state, a different Terraform root, and these are the
# only cross-root references this config needs. Both roles are defined
# in ../persistent/github-oidc.tf.
data "aws_iam_role" "github_actions_pr_cleanup" {
  name = "${var.project_name}-github-actions-pr-cleanup"
}

data "aws_iam_role" "github_actions_infra_lifecycle" {
  name = "${var.project_name}-github-actions-infra-lifecycle"
}

data "aws_availability_zones" "available" {
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

locals {
  # Two AZs is enough for a cluster that only exists for a working day —
  # EKS requires at least two for the control plane regardless.
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name = local.cluster_name
  cidr = var.vpc_cidr

  azs             = local.azs
  private_subnets = [for i, az in local.azs : cidrsubnet(var.vpc_cidr, 4, i)]
  public_subnets  = [for i, az in local.azs : cidrsubnet(var.vpc_cidr, 4, i + 8)]

  # One NAT gateway for the whole VPC rather than one per AZ: this stack
  # is destroyed and rebuilt every day, so the extra resilience of a NAT
  # per AZ isn't worth doubling that line item for the hours it's up.
  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true

  public_subnet_tags = {
    "kubernetes.io/role/elb"                     = "1"
    "kubernetes.io/cluster/${local.cluster_name}" = "shared"
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb"             = "1"
    "kubernetes.io/cluster/${local.cluster_name}" = "shared"
  }

  tags = local.tags
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  cluster_name    = local.cluster_name
  cluster_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Open by default because this is a personal demo cluster torn down
  # every night, not something left running — tighten
  # cluster_endpoint_public_access_cidrs before using this for anything
  # longer-lived than that.
  cluster_endpoint_public_access = true

  cluster_addons = {
    coredns    = { most_recent = true }
    kube-proxy = { most_recent = true }
    vpc-cni    = { most_recent = true }
  }

  eks_managed_node_group_defaults = {
    ami_type = "AL2023_x86_64_STANDARD"
  }

  eks_managed_node_groups = {
    default = {
      instance_types = [var.node_instance_type]
      min_size       = var.node_min_size
      max_size       = var.node_max_size
      desired_size   = var.node_desired_size
    }
  }

  # Maps both CI roles to the same Kubernetes RBAC group — no
  # AWS-managed policy attached, since the actual permission (delete
  # Namespace objects, nothing else) is granted by a ClusterRoleBinding
  # to this group name. See ../../k8s/96-namespace-cleanup-rbac.yaml.
  # github_actions_infra_lifecycle's entry has no current consumer —
  # rebuild-cluster.yml never deletes anything — but is kept for the
  # same reason its IAM role keeps destroy permissions (see
  # persistent/github-oidc.tf): a manual destroy-via-Actions workflow
  # would need to delete the `ingress-nginx` namespace itself first
  # (to deprovision its load balancer properly) before touching any
  # AWS-level resource, same as the removed idle-destroy.yml did.
  access_entries = {
    github_actions_pr_cleanup = {
      principal_arn     = data.aws_iam_role.github_actions_pr_cleanup.arn
      kubernetes_groups = ["namespace-cleanup"]
      type              = "STANDARD"
    }
    github_actions_infra_lifecycle = {
      principal_arn     = data.aws_iam_role.github_actions_infra_lifecycle.arn
      kubernetes_groups = ["namespace-cleanup"]
      type              = "STANDARD"
    }
  }

  tags = local.tags
}
