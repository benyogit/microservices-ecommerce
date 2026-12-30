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

# --- Infra lifecycle: a second, separate role for rebuild-cluster.yml
# (workflow_dispatch), which runs `terraform apply` on ephemeral/.
# Kept apart from the PR-cleanup role above because its job is
# categorically different — "can delete one Kubernetes Namespace
# object" vs. "can create/destroy the entire VPC and EKS cluster."
# Mixing them would mean every PR-close event runs with
# infra-admin-grade permissions it never needs.
#
# The permission policy below includes both create and delete actions
# — rebuild-cluster.yml only ever applies, but a destroy capability is
# kept here too in case a manual destroy-via-Actions workflow is added
# later (there was one, idle-destroy.yml, triggered on a schedule; it
# was removed, but the permissions a manual equivalent would need are
# the same as apply's, so there's nothing to add back if that happens
# — just a new workflow file). The permission policy is broad within
# EC2/EKS/IAM — genuinely as broad as `terraform apply`/`destroy` on
# ephemeral/ needs, which is no more than whoever has been running
# those commands by hand already has. The actual safety boundary is
# the trust policy: only a run of this one repo's own workflows, on
# `main`, can assume it — not a PR, not a fork, not any other branch
# or workflow.
#
# Disclosed limitation: this hasn't been exercised against a real
# `terraform apply`/`destroy` run (no Terraform CLI available in the
# sandbox this was written in — see the repo's commit history). Treat
# the first live run as a test: watch it, and expect to iterate on
# this policy if it hits an AccessDenied partway through.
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

    # A `workflow_dispatch` run against the `main` branch presents a
    # ref-based `sub` claim — see github_actions_trust above for the
    # PR-triggered contrast. Dispatching this workflow from any other
    # branch presents a different `sub` and simply fails to assume the
    # role; nothing in the workflow itself needs to enforce that.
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
  # terraform apply/destroy on ephemeral/'s VPC + EKS cluster + managed
  # node group, plus what `aws eks update-kubeconfig` in
  # rebuild-cluster.yml needs (eks:DescribeCluster). EC2/EKS
  # describe/list calls don't support resource-level permissions at
  # all, so those stay Resource = "*".
  statement {
    sid    = "EC2AndEKSLifecycleReadOnly"
    effect = "Allow"
    actions = [
      "ec2:Describe*",
      "eks:DescribeCluster",
      "eks:ListClusters",
      "eks:ListNodegroups",
      "eks:DescribeNodegroup",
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
      # The VPC module manages the VPC's default network ACL's entries
      # (replacing AWS's default allow-all rules) — this isn't a
      # distinct NACL *resource* this role creates (no
      # ec2:CreateNetworkAcl above), just entries on the one AWS
      # creates automatically with the VPC, so it's grouped with the
      # rest of this unconditioned provisioning statement rather than
      # the tag-conditioned teardown one below.
      "ec2:CreateNetworkAclEntry",
      "ec2:DeleteNetworkAclEntry",
      "ec2:ReplaceNetworkAclEntry",
      # The eks-managed-node-group submodule creates its own EC2 launch
      # template per node group (random-suffixed name, not something
      # this role creates deliberately with a name of its own
      # choosing) rather than letting EKS use a default one.
      "ec2:CreateLaunchTemplate",
      "ec2:CreateLaunchTemplateVersion",
      "ec2:ModifyLaunchTemplate",
      "ec2:DeleteLaunchTemplate",
      # EKS managed node groups launch their worker instances under
      # this role's own identity, not a separate EKS service-linked
      # role — confirmed by decoding the real run's
      # "not authorized to launch instances with this launch
      # template" AccessDenied via sts:DecodeAuthorizationMessage,
      # which showed the denied principal as this role, action
      # ec2:RunInstances.
      "ec2:RunInstances",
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
      # The node group's launch template tags instances with Project
      # at launch (same tags input as everything else this role
      # creates), so scaling the node group down is a tag-conditioned
      # teardown like the rest of this statement.
      "ec2:TerminateInstances",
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
      "eks:AssociateAccessPolicy",
      "eks:DisassociateAccessPolicy",
      "eks:TagResource",
      "eks:UntagResource",
    ]
    resources = [
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/${var.project_name}-${var.environment}",
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:nodegroup/${var.project_name}-${var.environment}/*/*",
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:addon/${var.project_name}-${var.environment}/*/*",
      # An access entry's real ARN has four segments after the cluster
      # name (e.g. .../role/<account>/<role-name>/<uuid>), not the
      # three this originally assumed — AssociateAccessPolicy's
      # AccessDenied on the real ARN caught the mismatch.
      "arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:access-entry/${var.project_name}-${var.environment}/*/*/*/*",
    ]
  }

  # DescribeAddonVersions doesn't support resource-level scoping — it's
  # describing what versions AWS publishes, not anything in this
  # account — same reasoning as the other Describe*/List* statements.
  statement {
    sid       = "EKSAddonVersionLookup"
    effect    = "Allow"
    actions   = ["eks:DescribeAddonVersions"]
    resources = ["*"]
  }

  # The eks-managed-node-group submodule resolves the current AMI
  # release version from this AWS-published parameter (no
  # ami_release_version is pinned in ephemeral/main.tf) — it's a public
  # parameter owned by the `aws` service, not this account, hence the
  # account-less ARN form (double colon).
  statement {
    sid       = "EKSOptimizedAMILookup"
    effect    = "Allow"
    actions   = ["ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.aws_region}::parameter/aws/service/eks/optimized-ami/*"]
  }

  # The EKS module creates its own IRSA OIDC provider per cluster —
  # this is a different provider from aws_iam_openid_connect_provider
  # above (that one federates GitHub Actions; this one federates the
  # cluster's own service accounts, e.g. ebs_csi_irsa's trust policy).
  # Its ARN is only known after the cluster exists (EKS generates the
  # issuer's unique ID), so this is scoped by provider URL pattern
  # instead of a fixed ARN.
  statement {
    sid    = "ClusterOIDCProvider"
    effect = "Allow"
    actions = [
      "iam:CreateOpenIDConnectProvider",
      "iam:DeleteOpenIDConnectProvider",
      "iam:TagOpenIDConnectProvider",
      "iam:UntagOpenIDConnectProvider",
      "iam:ListOpenIDConnectProviderTags",
      "iam:UpdateOpenIDConnectProviderThumbprint",
    ]
    resources = [
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/oidc.eks.${var.aws_region}.amazonaws.com/id/*",
    ]
  }

  # EKS auto-creates two account-wide service-linked roles the first
  # time they're needed in this account — one for the cluster itself,
  # a second (AWSServiceRoleForAmazonEKSNodegroup) the first time a
  # managed node group is created — one-time things, but the caller
  # still needs permission to trigger them. Resource = "*" is how AWS
  # documents this permission; the AWSServiceName condition is what
  # actually restricts it to these two EKS roles rather than any AWS
  # service's service-linked role.
  statement {
    sid       = "EKSServiceLinkedRole"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values   = ["eks.amazonaws.com", "eks-nodegroup.amazonaws.com"]
    }
  }

  # Before creating a node group, EKS checks whether its
  # service-linked role already exists via iam:GetRole on the role
  # itself — a separate permission from CreateServiceLinkedRole above,
  # confirmed by the real run failing with "Failed to validate if SLR:
  # AWSServiceRoleForAmazonEKSNodegroup already exists due to missing
  # permissions for 'iam:GetRole'". The exact-ARN form of this
  # statement still hit the same AccessDenied on a second real run
  # (iam:SimulatePrincipalPolicy confirmed it as "allowed" by then, so
  # this was IAM-side propagation lag rather than an ARN mismatch) —
  # widened to Resource = "*" to stop depending on that timing.
  statement {
    sid       = "EKSServiceLinkedRoleLookup"
    effect    = "Allow"
    actions   = ["iam:GetRole"]
    resources = ["*"]
  }

  # IAM roles/policies the EKS module creates for the cluster, node
  # group, and the EBS CSI driver's IRSA role — scoped by name prefix
  # rather than left open to every role/policy in the account.
  # ephemeral/main.tf pins iam_role_name and policy_name on every one
  # of these so they fall under ${var.project_name}-*; the module
  # defaults (e.g. "default-eks-node-group-<random>", "EBS_CSI-<random>")
  # don't. iam:PassRole is what lets EKS/the node group actually use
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
      "iam:CreatePolicy",
      "iam:DeletePolicy",
      "iam:GetPolicy",
      "iam:GetPolicyVersion",
      "iam:ListPolicyVersions",
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
      "iam:TagPolicy",
      "iam:UntagPolicy",
    ]
    resources = [
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.project_name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:instance-profile/${var.project_name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/${var.project_name}-*",
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/*",
    ]
  }

  # The EKS module creates its own KMS key for cluster secrets
  # encryption (no key ID exists yet to scope Create/Tag calls to, same
  # reasoning as EC2Create above) and a CloudWatch Logs log group for
  # the control plane.
  statement {
    sid    = "ClusterEncryptionKey"
    effect = "Allow"
    actions = [
      "kms:CreateKey",
      "kms:DescribeKey",
      "kms:GetKeyPolicy",
      "kms:PutKeyPolicy",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:CreateAlias",
      "kms:DeleteAlias",
      "kms:EnableKeyRotation",
      "kms:ScheduleKeyDeletion",
      "kms:ListResourceTags",
      # ListAliases doesn't support resource-level scoping at all — AWS
      # only lets it be granted account-wide, same as the Describe*
      # actions in EC2AndEKSLifecycleReadOnly above.
      "kms:ListAliases",
    ]
    resources = ["*"]
  }

  statement {
    sid    = "ClusterControlPlaneLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogGroup",
      "logs:DeleteLogGroup",
      "logs:PutRetentionPolicy",
      "logs:TagResource",
      "logs:ListTagsForResource",
    ]
    # Both forms are listed because different CloudWatch Logs actions
    # address the log group ARN differently: ListTagsForResource (and
    # evidently others) use the bare log-group ARN with no trailing
    # suffix, while the ":*" form is the conventional one for actions
    # scoped to the group's log streams too.
    resources = [
      "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/${var.project_name}-${var.environment}/cluster",
      "arn:aws:logs:${var.aws_region}:${data.aws_caller_identity.current.account_id}:log-group:/aws/eks/${var.project_name}-${var.environment}/cluster:*",
    ]
  }

  # DescribeLogGroups, like kms:ListAliases above, doesn't support
  # resource-level scoping — it's a list operation over every log
  # group in the account/region, not one specific group.
  statement {
    sid       = "ClusterControlPlaneLogsDescribe"
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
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

# --- Image build: a third role, for build-and-push.yml (push to
# `main`). Deliberately not infra_lifecycle, even though both trigger
# on the same branch ref and so present the same `sub` claim — "push
# Docker images to these three ECR repos" and "create/destroy the
# entire VPC and EKS cluster" are categorically different capabilities,
# same reasoning as why pr_cleanup and infra_lifecycle are already two
# separate roles rather than one. Narrower trust wouldn't fix that:
# the risk being bounded here is what this role can do once assumed,
# not just who can assume it.
data "aws_iam_policy_document" "github_actions_image_build_trust" {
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

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:ref:refs/heads/${var.github_default_branch}"]
    }
  }
}

resource "aws_iam_role" "github_actions_image_build" {
  name               = "${var.project_name}-github-actions-image-build"
  assume_role_policy = data.aws_iam_policy_document.github_actions_image_build_trust.json
}

data "aws_iam_policy_document" "image_build_permissions" {
  # GetAuthorizationToken doesn't support resource-level scoping — it's
  # how you authenticate to ECR at all, before any specific repository
  # is in play. The actual push actions are scoped to exactly the
  # three repos persistent/ creates.
  statement {
    sid       = "ECRAuth"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "ECRPush"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:GetDownloadUrlForLayer",
      "ecr:PutImage",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:BatchGetImage",
    ]
    resources = [for repo in aws_ecr_repository.service : repo.arn]
  }
}

resource "aws_iam_role_policy" "image_build_permissions" {
  name   = "ecr-push"
  role   = aws_iam_role.github_actions_image_build.id
  policy = data.aws_iam_policy_document.image_build_permissions.json
}
