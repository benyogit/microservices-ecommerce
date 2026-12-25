#!/usr/bin/env bash
# One-time bootstrap: applies terraform/persistent/ (state backend, ECR
# repos, the GitHub OIDC provider, and the three CI roles) against real
# AWS, then sets the three GitHub Actions repository variables those
# roles' ARNs go into. Run this once, by hand, with your own AWS
# credentials — not any of the CI roles it creates, since they don't
# exist yet until this runs. See ../README.md's "Bootstrap" section for
# the manual version of this same sequence; this script just automates
# it end to end, including the `gh variable set` calls that section
# lists as separate copy-paste steps.
#
# Needs: terraform, the AWS CLI (configured with real credentials of
# your own, not a CI role), and the GitHub CLI (`gh`, authenticated
# with permission to set Actions variables on this repository).
#
# Usage: ./bootstrap-persistent.sh [--yes]
#   --yes   skip terraform's interactive approval prompt
#           (terraform apply -auto-approve) — everything this creates
#           is idempotent/safe to re-run, but it's still real,
#           billable AWS infrastructure, so this isn't the default.
set -euo pipefail

for cmd in terraform aws gh; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: $cmd is required but not installed" >&2
    exit 1
  fi
done

if ! aws sts get-caller-identity >/dev/null 2>&1; then
  echo "error: no working AWS credentials found (aws sts get-caller-identity failed)." >&2
  echo "Configure your own AWS credentials first — this script is what creates the CI roles, so none of those exist yet to use instead." >&2
  exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
  echo "error: gh is not authenticated. Run 'gh auth login' first." >&2
  exit 1
fi

cd "$(dirname "$0")/../persistent"

echo "==> terraform init"
terraform init

echo "==> terraform apply"
if [ "${1:-}" = "--yes" ]; then
  terraform apply -auto-approve
else
  terraform apply
fi

echo "==> Setting GitHub Actions repository variables"
repo="$(gh repo view --json nameWithOwner -q .nameWithOwner)"

pr_cleanup_arn=$(terraform output -raw github_actions_pr_cleanup_role_arn)
infra_lifecycle_arn=$(terraform output -raw github_actions_infra_lifecycle_role_arn)
image_build_arn=$(terraform output -raw github_actions_image_build_role_arn)

gh variable set AWS_OIDC_ROLE_ARN --repo "$repo" --body "$pr_cleanup_arn"
gh variable set AWS_INFRA_LIFECYCLE_ROLE_ARN --repo "$repo" --body "$infra_lifecycle_arn"
gh variable set AWS_IMAGE_BUILD_ROLE_ARN --repo "$repo" --body "$image_build_arn"

echo
echo "Done. Repository variables set on ${repo}:"
echo "  AWS_OIDC_ROLE_ARN            = ${pr_cleanup_arn}"
echo "  AWS_INFRA_LIFECYCLE_ROLE_ARN = ${infra_lifecycle_arn}"
echo "  AWS_IMAGE_BUILD_ROLE_ARN     = ${image_build_arn}"
echo
echo "Next: run ./ephemeral-init.sh (wires ephemeral/'s S3 backend), then"
echo "push to main (build-and-push.yml) or run rebuild-cluster.yml from the"
echo "Actions tab."
