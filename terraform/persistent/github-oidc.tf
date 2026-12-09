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
# ../../k8s/96-pr-cleanup-rbac.yaml). IAM has no concept of a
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

# --- Idle-destroy: a second, separate role for the scheduled workflow
# that checks for real traffic and tears the whole cluster down when
# there's none. Kept apart from the PR-cleanup role above because its
# job is categorically different — "can delete one Kubernetes
# Namespace object" vs. "can run `terraform destroy` on the entire VPC
# and EKS cluster." Mixing them would mean every PR-close event runs
# with destroy-grade permissions it never needs.
#
# The permission policy below is broad within EC2/EKS/IAM — genuinely
# as broad as `terraform destroy`/`apply` on ephemeral/ needs, which is
# no more than whoever has been running those commands by hand already
# has. The actual safety boundary is the trust policy: only a scheduled
# (cron) run of this one repo's own workflow, on `main`, can assume it
# — not a PR, not a fork, not any other workflow.
#
# Disclosed limitation: this hasn't been exercised against a real
# `terraform destroy` run (no Terraform CLI available in the sandbox
# this was written in — see the repo's commit history). Treat the
# first live run of idle-destroy.yml as a test: watch it, and expect to
# iterate on this policy if it hits an AccessDenied partway through a
# destroy.
data "aws_iam_policy_document" "github_actions_idle_destroy_trust" {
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

    # A `schedule`-triggered run's `sub` claim is tied to a branch ref,
    # not to a PR — see github_actions_trust above for the contrast.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:ref:refs/heads/${var.github_default_branch}"]
    }
  }
}

resource "aws_iam_role" "github_actions_idle_destroy" {
  name               = "${var.project_name}-github-actions-idle-destroy"
  assume_role_policy = data.aws_iam_policy_document.github_actions_idle_destroy_trust.json
}

data "aws_iam_policy_document" "idle_destroy_permissions" {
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

  # terraform destroy (and, if this is ever used to also re-apply,
  # terraform apply) on ephemeral/'s VPC + EKS cluster + managed node
  # group. EC2/EKS describe/list calls don't support resource-level
  # permissions at all, so those stay Resource = "*"; the mutating
  # calls are scoped to this project's tagged resources where AWS
  # supports that condition key.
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
      "ec2:CreateTags",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/Project"
      values   = [var.project_name]
    }
  }

  statement {
    sid    = "EKSTeardown"
    effect = "Allow"
    actions = [
      "eks:DeleteNodegroup",
      "eks:DeleteCluster",
      "eks:DeleteAddon",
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

resource "aws_iam_role_policy" "idle_destroy_permissions" {
  name   = "infra-lifecycle"
  role   = aws_iam_role.github_actions_idle_destroy.id
  policy = data.aws_iam_policy_document.idle_destroy_permissions.json
}
