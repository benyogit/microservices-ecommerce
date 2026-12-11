output "aws_region" {
  value = var.aws_region
}

output "tf_state_bucket" {
  value = aws_s3_bucket.tf_state.bucket
}

output "tf_lock_table" {
  value = aws_dynamodb_table.tf_lock.name
}

output "ecr_repository_urls" {
  description = "Map of service name -> ECR repository URL, for docker push/pull and k8s manifests."
  value       = { for name, repo in aws_ecr_repository.service : name => repo.repository_url }
}

output "catalogue_media_bucket" {
  description = "Must match STORAGE_BUCKET in k8s/30-catalogue-service.yaml and k8s/base/catalogue-service.yaml exactly — nothing wires this automatically today."
  value       = aws_s3_bucket.catalogue_media.bucket
}

output "github_actions_pr_cleanup_role_arn" {
  description = "Set this as the AWS_OIDC_ROLE_ARN repository variable in GitHub Actions (Settings > Secrets and variables > Actions > Variables) — .github/workflows/pr-cleanup.yml reads it from there."
  value       = aws_iam_role.github_actions_pr_cleanup.arn
}

output "github_actions_infra_lifecycle_role_arn" {
  description = "Set this as the AWS_INFRA_LIFECYCLE_ROLE_ARN repository variable in GitHub Actions — both .github/workflows/idle-destroy.yml and rebuild-cluster.yml read it from there."
  value       = aws_iam_role.github_actions_infra_lifecycle.arn
}
