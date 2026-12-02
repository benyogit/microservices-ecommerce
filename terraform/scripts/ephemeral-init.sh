#!/usr/bin/env bash
# Wires ephemeral/'s S3 backend to the bucket/table persistent/ created,
# then runs `terraform init`. Run once after persistent/ is first applied,
# and again any time persistent/'s outputs change (which should be rare —
# see ../README.md).
set -euo pipefail

cd "$(dirname "$0")/../persistent"
bucket=$(terraform output -raw tf_state_bucket)
table=$(terraform output -raw tf_lock_table)
region=$(terraform output -raw aws_region)

cd "../ephemeral"
cat > backend.hcl <<EOF
bucket         = "${bucket}"
key            = "ephemeral/terraform.tfstate"
region         = "${region}"
dynamodb_table = "${table}"
encrypt        = true
EOF

terraform init -backend-config=backend.hcl -reconfigure
echo "ephemeral/ now backed by s3://${bucket}/ephemeral/terraform.tfstate"
