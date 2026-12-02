# Terraform

Provisions the AWS infrastructure for running this project's services on
EKS. Split into two Terraform roots with different lifecycles, because
they're meant to be destroyed on different schedules:

- **`persistent/`** — the Terraform state backend (S3 bucket + DynamoDB
  lock table) and the ECR repositories. Applied once, rarely touched
  again. Every resource here has `lifecycle { prevent_destroy = true }`
  as a guard against ever running `terraform destroy` against this root
  by habit.
- **`ephemeral/`** — the VPC, EKS cluster, and node group. Meant to be
  destroyed every night and rebuilt every morning: an idle EKS control
  plane costs money every hour it exists regardless of whether anything
  is running on it, and a NAT Gateway does too, so tearing both down
  overnight is the actual point of splitting these two roots apart.

Terraform doesn't provision anything inside the cluster (ingress-nginx,
the services themselves) — that stays `kubectl apply`, same as the local
`kind` setup in `../k8s/`. This repo's Terraform is scoped to "does the
AWS infrastructure exist," not "is the app running on it."

## Bootstrap (one-time)

`persistent/` has nowhere to put its own state — it's the thing that
creates where state lives — so it's applied once with local state:

```sh
cd persistent
terraform init
terraform apply
```

That local `terraform.tfstate` is the only source of truth for
`persistent/`'s resources from then on; don't delete it. (You could
migrate it into the bucket it just created with
`terraform init -migrate-state` pointed at an S3 backend block, but for a
root this static, local state is simpler and there's nothing wrong with
leaving it that way.)

Then wire `ephemeral/`'s S3 backend to the bucket/table that just got
created, and initialize it:

```sh
cd ../
./scripts/ephemeral-init.sh
```

This only needs to run again if `persistent/` is ever destroyed and
recreated (which should essentially never happen).

## Nightly cycle

```sh
cd ephemeral

# morning
terraform apply

# get kubectl pointed at the new cluster (also printed as an output)
aws eks update-kubeconfig --name microservices-ecommerce-dev --region us-east-1

# bring the app up on it
kubectl apply -f ../../k8s/
# ... plus ingress-nginx, per ../../k8s/README.md

# night
terraform destroy
```

Nothing here triggers this automatically yet — these commands are run by
hand (or wired into whatever scheduler you prefer later; a GitHub Actions
cron workflow calling `terraform apply`/`destroy` is the natural next
step, just not built here).

## Why this instance type / node count

`eks_managed_node_groups.default` defaults to two `t3.medium` nodes —
enough to run catalogue-service, cart-service, Mongo, Redis, and Kafka's
single broker from `../k8s/` without over-provisioning a cluster that
only exists for a working day. Bump `node_instance_type`/`node_desired_size`
(`ephemeral/variables.tf`) if you add services that need more headroom.

## What's deliberately not here yet

- **IRSA roles for individual services** (e.g. an S3-scoped role for
  catalogue-service's media uploads, replacing the static
  `AWS_ACCESS_KEY_ID`/`AWS_SECRET_ACCESS_KEY` env vars it uses today) —
  `ephemeral/outputs.tf` exposes `oidc_provider_arn` and
  `cluster_oidc_issuer_url` for exactly this, but no role is defined yet.
- **Scheduled apply/destroy** — see "Nightly cycle" above.
- **A tighter `cluster_endpoint_public_access_cidrs`** — wide open by
  default, which is a reasonable tradeoff for a cluster that's only ever
  up for a few hours at a time, not for anything longer-lived.
