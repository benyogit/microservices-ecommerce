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

# EKS doesn't ship a default StorageClass the way kind does — Mongo/
# Kafka/Redis's PersistentVolumeClaims (k8s/10-mongo.yaml etc.) need
# the EBS CSI driver installed before they can bind to anything, which
# in turn needs its own IRSA role (it calls the EC2 volume APIs on the
# cluster's behalf). Using the official submodule rather than
# hand-writing this trust policy — it's exactly the kind of
# well-documented, standard IRSA setup it exists for. This submodule
# lives in the iam/aws module, not eks/aws — it moved out from under
# eks/aws (and dropped the -eks suffix) as of that module's v21.
module "ebs_csi_irsa" {
  source  = "terraform-aws-modules/iam/aws//modules/iam-role-for-service-accounts"
  version = "~> 6.0"

  name = "${local.cluster_name}-ebs-csi"
  # Without this, the created policy defaults to a bare "EBS_CSI-<random>"
  # name — not prefixed with the role name at all — which falls outside
  # the IAMForClusterAndNodeRoles policy's ${var.project_name}-* scope.
  policy_name = "${local.cluster_name}-ebs-csi"

  attach_ebs_csi_policy = true

  oidc_providers = {
    main = {
      provider_arn               = module.eks.oidc_provider_arn
      namespace_service_accounts = ["kube-system:ebs-csi-controller-sa"]
    }
  }

  tags = local.tags
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  # v21 dropped the cluster_ prefix from most root variables (cluster_name
  # -> name, cluster_version -> kubernetes_version, etc.) to match the
  # underlying API more closely — these aren't the old v19/v20 names.
  name               = local.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Open by default because this is a personal demo cluster torn down
  # every night, not something left running — tighten
  # endpoint_public_access_cidrs before using this for anything
  # longer-lived than that.
  endpoint_public_access = true

  addons = {
    coredns    = { most_recent = true }
    kube-proxy = { most_recent = true }
    vpc-cni    = { most_recent = true }
  }

  # v21 removed eks_managed_node_group_defaults — ami_type moves into
  # each entry of eks_managed_node_groups instead.
  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.node_instance_type]
      min_size       = var.node_min_size
      max_size       = var.node_max_size
      desired_size   = var.node_desired_size
      # Without this, the module names the role "default-eks-node-group-
      # <random>" — not prefixed with the project name at all — which
      # falls outside the IAMForClusterAndNodeRoles policy's
      # ${var.project_name}-* scope. use_name_prefix is off because the
      # name as a *prefix* plus the module's appended random suffix
      # exceeds IAM's 38-char name_prefix limit for this cluster name.
      iam_role_name            = "${local.cluster_name}-node-group"
      iam_role_use_name_prefix = false
    }
  }

  # Both CI roles get the namespace-cleanup Kubernetes RBAC group — no
  # AWS-managed policy attached, since that specific permission (delete
  # Namespace objects, nothing else) is granted by a ClusterRoleBinding
  # to this group name. See ../../k8s/96-namespace-cleanup-rbac.yaml.
  # github_actions_pr_cleanup needs nothing more than that.
  #
  # github_actions_infra_lifecycle needs real cluster access on top of
  # it — rebuild-cluster.yml creates namespaces/Secrets and
  # `helm install`s Kong/Istio/Argo CD, none of which the
  # namespace-cleanup group covers. The module defaults
  # `enable_cluster_creator_admin_permissions` to false (v21), so the
  # principal that runs `terraform apply` gets no implicit admin
  # access either — deliberately not relied on anyway, to keep every
  # grant an explicit, auditable line here rather than an implicit
  # side effect of who happened to apply Terraform. `policy_associations`
  # attaches AWS's own `AmazonEKSClusterAdminPolicy` EKS access policy,
  # cluster-scoped, to get it the rest of the way.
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

      policy_associations = {
        cluster_admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

  tags = local.tags
}

# Deliberately a standalone resource, not an entry in module.eks's
# own `addons` map above: this addon's service_account_role_arn
# needs module.ebs_csi_irsa.arn, which itself needs
# module.eks.oidc_provider_arn — folding it into addons would
# make module.eks depend on its own output through ebs_csi_irsa, a
# cycle Terraform can't resolve. As a resource outside the module, it
# can depend on both module.eks and module.ebs_csi_irsa without either
# of them depending on it.
resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = module.eks.cluster_name
  addon_name                  = "aws-ebs-csi-driver"
  service_account_role_arn    = module.ebs_csi_irsa.arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = local.tags
}
