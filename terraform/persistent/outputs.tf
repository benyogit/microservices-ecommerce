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
