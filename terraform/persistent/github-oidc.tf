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
