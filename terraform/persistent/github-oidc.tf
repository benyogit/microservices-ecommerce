# Lets GitHub Actions workflows in this one repo assume an AWS role
# without storing any AWS credentials as a GitHub secret — the workflow
# exchanges its own OIDC token for temporary credentials at run time.
# Account-wide and stable, which is why this lives in persistent/
# alongside the state backend/ECR rather than in ephemeral/: an IAM
# OIDC provider and role don't depend on the EKS cluster existing, and
# there's exactly one of these regardless of how many times the cluster
# gets destroyed and rebuilt.

data "tls_certificate" "github_actions" {
  url = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_openid_connect_provider" "github_actions" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github_actions.certificates[0].sha1_fingerprint]
}

data "aws_iam_policy_document" "github_actions_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github_actions.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Scoped to this repo's `pull_request`-triggered workflows
    # specifically (GitHub's `sub` claim format varies by trigger type) —
    # a push-triggered or manually-dispatched workflow in this same repo
    # can't assume this role with this condition in place.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:pull_request"]
    }
  }
}

resource "aws_iam_role" "github_actions_pr_cleanup" {
  name               = "${var.project_name}-github-actions-pr-cleanup"
  assume_role_policy = data.aws_iam_policy_document.github_actions_trust.json
}

# Only enough to find and authenticate to the cluster
# (`aws eks update-kubeconfig`) — deleting the namespace itself is
# authorized separately, by the EKS access entry + ClusterRole this
# role is bound to (see ephemeral/main.tf's `access_entries` and
# ../../k8s/96-namespace-cleanup-rbac.yaml). IAM has no concept of a
# Kubernetes Namespace object to scope a policy to.
data "aws_iam_policy_document" "pr_cleanup_permissions" {
  statement {
    effect    = "Allow"
    actions   = ["eks:DescribeCluster"]
    resources = ["arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/${var.project_name}-${var.environment}"]
  }
}

resource "aws_iam_role_policy" "pr_cleanup_permissions" {
  name   = "eks-describe-cluster"
  role   = aws_iam_role.github_actions_pr_cleanup.id
  policy = data.aws_iam_policy_document.pr_cleanup_permissions.json
}

# --- Infra lifecycle: a second, separate role shared by the two
# workflows that run `terraform apply`/`destroy` on ephemeral/ —
# idle-destroy.yml (scheduled) and rebuild-cluster.yml (manual,
# workflow_dispatch). Kept apart from the PR-cleanup role above because
# its job is categorically different — "can delete one Kubernetes
# Namespace object" vs. "can create/destroy the entire VPC and EKS
# cluster." Mixing them would mean every PR-close event runs with
# infra-admin-grade permissions it never needs. One role covers both
# workflows rather than two near-identical ones because both present
# the same OIDC `sub` claim (tied to the `main` branch ref, whether the
# run was triggered by `schedule` or `workflow_dispatch`) and need the
# identical permission set — apply and destroy are the same
# capability in IAM's eyes.
#
# The permission policy below is broad within EC2/EKS/IAM — genuinely
# as broad as `terraform apply`/`destroy` on ephemeral/ needs, which is
# no more than whoever has been running those commands by hand already
# has. The actual safety boundary is the trust policy: only a run of
# this one repo's own workflows, on `main`, can assume it — not a PR,
# not a fork, not any other branch or workflow.
#
# Disclosed limitation: this hasn't been exercised against a real
# `terraform apply`/`destroy` run (no Terraform CLI available in the
# sandbox this was written in — see the repo's commit history). Treat
# the first live run of either workflow as a test: watch it, and
# expect to iterate on this policy if it hits an AccessDenied partway
# through.
data "aws_iam_policy_document" "github_actions_infra_lifecycle_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github_actions.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Both a `schedule`-triggered run and a `workflow_dispatch` run
    # against the `main` branch present this same ref-based `sub`
    # claim — see github_actions_trust above for the PR-triggered
    # contrast. Dispatching this workflow from any other branch
    # presents a different `sub` and simply fails to assume the role;
    # nothing in the workflow itself needs to enforce that.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:ref:refs/heads/${var.github_default_branch}"]
    }
  }
}

resource "aws_iam_role" "github_actions_infra_lifecycle" {
  name               = "${var.project_name}-github-actions-infra-lifecycle"
  assume_role_policy = data.aws_iam_policy_document.github_actions_infra_lifecycle_trust.json
}

data "aws_iam_policy_document" "infra_lifecycle_permissions" {
  # Reading the activity signal: the Ingress's load balancer and its
  # CloudWatch RequestCount. All read-only; none of these AWS actions
  # support resource-level restriction, hence Resource = "*" throughout
  # this statement specifically.
  statement {
    sid    = "ReadActivitySignal"
    effect = "Allow"
    actions = [
      "cloudwatch:GetMetricData",
      "cloudwatch:ListMetrics",
      "tag:GetResources",
      "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeTags",
      "eks:DescribeCluster",
      "eks:ListNodegroups",
      "eks:DescribeNodegroup",
    ]
    resources = ["*"]
  }

  # terraform apply/destroy on ephemeral/'s VPC + EKS cluster + managed
  # node group. EC2/EKS describe/list calls don't support
  # resource-level permissions at all, so those stay Resource = "*".
  statement {
    sid    = "EC2AndEKSLifecycleReadOnly"
    effect = "Allow"
    actions = [
      "ec2:Describe*",
      "eks:ListClusters",
      "eks:ListAddons",
      "eks:DescribeAddon",
      "eks:ListAccessEntries",
      "eks:DescribeAccessEntry",
      "eks:ListAssociatedAccessPolicies",
      "autoscaling:Describe*",
    ]
    resources = ["*"]
  }

  # Create* actions can't be scoped by `aws:ResourceTag` — the
  # resource doesn't carry the tag yet at the moment it's being
  # created, so a condition requiring it would just deny the create.
  # Resource = "*" here is normal for a role that provisions new
  # VPCs/subnets/etc. of its own, same as any Terraform operator has.
  statement {
    sid    = "EC2Create"
    effect = "Allow"
    actions = [
      "ec2:CreateVpc",
      "ec2:CreateSubnet",
      "ec2:CreateRouteTable",
      "ec2:CreateRoute",
      "ec2:AssociateRouteTable",
      "ec2:CreateInternetGateway",
      "ec2:AttachInternetGateway",
      "ec2:CreateNatGateway",
      "ec2:AllocateAddress",
      "ec2:AssociateAddress",
      "ec2:CreateSecurityGroup",
      "ec2:AuthorizeSecurityGroupIngress",
      "ec2:AuthorizeSecurityGroupEgress",
      "ec2:ModifyVpcAttribute",
      "ec2:ModifySubnetAttribute",
      "ec2:CreateTags",
    ]
    resources = ["*"]
  }

  # Mutating/deleting resources that already exist — these do carry
  # the Project tag by the time this runs (VPC/subnets/etc. are tagged
  # inline at creation, in the statement above), so conditioning on it
  # here is a real restriction: this role can only tear down this
  # project's own resources, not any other VPC/subnet in the account.
  statement {
    sid    = "EC2Teardown"
    effect = "Allow"
    actions = [
      "ec2:DeleteVpc",
      "ec2:DeleteSubnet",
      "ec2:DeleteRouteTable",
      "ec2:DeleteRoute",
      "ec2:DisassociateRouteTable",
      "ec2:DeleteInternetGateway",
      "ec2:DetachInternetGateway",
      "ec2:DeleteNatGateway",
      "ec2:ReleaseAddress",
      "ec2:DisassociateAddress",
      "ec2:DeleteSecurityGroup",
      "ec2:RevokeSecurityGroupIngress",
      "ec2:RevokeSecurityGroupEgress",
      "ec2:DeleteTags",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_name]
    }
  }

  # EKS resource names/ARNs are deterministic (we choose them), unlike
  # EC2's auto-generated IDs — so Create and Delete can share one
  # ARN-scoped statement instead of needing the tag-condition split
  # EC2 needed above.
  statement {
    sid    = "EKSLifecycle"
    effect = "Allow"
    actions = [
      "eks:CreateCluster",
      "eks:DeleteCluster",
      "eks:CreateNodegroup",
      "eks:DeleteNodegroup",
      "eks:CreateAddon",
      "eks:DeleteAddon",
      "eks:CreateAccessEntry",
      "eks:DeleteAccessEntry",
      "eks:TagResource",
      "eks:UntagResource",
    ]
    resources = [
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/${var.project_name}-${var.environment}",
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:nodegroup/${var.project_name}-${var.environment}/*/*",
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:addon/${var.project_name}-${var.environment}/*/*",
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:access-entry/${var.project_name}-${var.environment}/*/*/*",
    ]
  }

  # IAM roles the EKS module creates for the cluster and node group —
  # scoped by name prefix rather than left open to every role in the
  # account. iam:PassRole is what lets EKS/the node group actually use
  # these roles; it's the single IAM permission worth being most
  # careful with, which is why it's restricted here rather than granted
  # account-wide.
  statement {
    sid    = "IAMForClusterAndNodeRoles"
    effect = "Allow"
    actions = [
      "iam:GetRole",
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:GetRolePolicy",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
      "iam:ListRolePolicies",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListInstanceProfilesForRole",
      "iam:CreateInstanceProfile",
      "iam:DeleteInstanceProfile",
      "iam:AddRoleToInstanceProfile",
      "iam:RemoveRoleFromInstanceProfile",
      "iam:GetInstanceProfile",
      "iam:GetOpenIDConnectProvider",
      "iam:PassRole",
    ]
    resources = [
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.project_name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:instance-profile/${var.project_name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/*",
    ]
  }

  # The S3/DynamoDB state backend itself — same access any Terraform
  # operator needs against this bucket/table, scoped to the one state
  # key ephemeral/ uses.
  statement {
    sid    = "TerraformStateBackend"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:ListBucket",
    ]
    resources = [
      "arn:aws:s3:::${aws_s3_bucket.tf_state.bucket}",
      "arn:aws:s3:::${aws_s3_bucket.tf_state.bucket}/ephemeral/*",
    ]
  }

  statement {
    sid       = "TerraformStateLock"
    effect    = "Allow"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem", "dynamodb:DescribeTable"]
    resources = [aws_dynamodb_table.tf_lock.arn]
  }
}

resource "aws_iam_role_policy" "infra_lifecycle_permissions" {
  name   = "infra-lifecycle"
  role   = aws_iam_role.github_actions_infra_lifecycle.id
  policy = data.aws_iam_policy_document.infra_lifecycle_permissions.json
}
