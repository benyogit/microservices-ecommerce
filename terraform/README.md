# Terraform

Provisions the AWS infrastructure for running this project's services on
EKS. Split into two Terraform roots with different lifecycles, because
they're meant to be destroyed on different schedules:

- **`persistent/`** — the Terraform state backend (S3 bucket + DynamoDB
  lock table), the ECR repositories, the S3 bucket catalogue-service
  stores product images in, and an AWS IAM OIDC provider + roles that
  let GitHub Actions authenticate to AWS without a stored credential.
  Applied once, rarely touched again. Every state/ECR/media resource
  here has `lifecycle { prevent_destroy = true }` as a guard against
  ever running `terraform destroy` against this root by habit.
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

Finally, set the GitHub Actions repository variables the two workflows
need (Settings > Secrets and variables > Actions > Variables):

```sh
terraform -chdir=persistent output -raw github_actions_pr_cleanup_role_arn
# -> set this as AWS_OIDC_ROLE_ARN

terraform -chdir=persistent output -raw github_actions_infra_lifecycle_role_arn
# -> set this as AWS_INFRA_LIFECYCLE_ROLE_ARN
```

## Bringing it up and down

Bringing it up is a button-press — see "Rebuild" below, which
automates everything here except the last two lines. Tearing it down
is still a manual command; nothing here does that automatically. The
full sequence:

```sh
cd ephemeral

# up
terraform apply

# get kubectl pointed at the new cluster (also printed as an output)
aws eks update-kubeconfig --name microservices-ecommerce-dev --region us-east-1

# install ingress-nginx — the AWS manifest (Service: type=LoadBalancer),
# not kind's from ../../k8s/README.md step 2. EKS provisions a Classic
# ELB for this automatically with no extra setup (AWS Load Balancer
# Controller not installed/needed for this).
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/aws/deploy.yaml
kubectl wait --namespace ingress-nginx \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller \
  --timeout=180s

# bring the app up on it
kubectl apply -f ../../k8s/

# down — delete ingress-nginx FIRST. Its load balancer is an AWS
# resource that Kubernetes provisioned, not something Terraform created
# or tracks; destroying the VPC/cluster out from under it instead of
# letting the in-cluster controller deprovision it first leaves that
# load balancer orphaned, billing forever with nothing in any Terraform
# state to show for it.
kubectl delete namespace ingress-nginx --wait --timeout=120s
terraform destroy
```

Nothing watches for idle time or tears this down on its own (that
existed briefly as a scheduled `idle-destroy.yml` workflow and was
removed — see "What's deliberately not here yet") — remember to run
the "down" half yourself when you're done with it.

## Rebuild

`.github/workflows/rebuild-cluster.yml` — `workflow_dispatch` only, run
by hand from the Actions tab right before you actually need the
cluster (a demo, an interview). Runs the full "up" sequence above:
`terraform apply`, install ingress-nginx, `kubectl apply -f k8s/`, and
prints the Ingress's hostname at the end.

Deliberately manual: nothing here guesses when the cluster is worth
paying for, in either direction — you decide when to bring it up, and
you decide when to tear it down.

**Disclosed limitation**: this hasn't been exercised against a real
`terraform apply` run — no Terraform CLI was available to test with in
the sandbox this was written in (see commit history for the
specifics). Treat the first live run as a test and watch it; the IAM
policy is a reasonable-effort reconstruction of what apply needs, not
something verified end-to-end.

## Feature environments

`k8s/overlays/feature/` (see its own README) deploys a namespaced,
per-PR copy of catalogue-service/cart-service onto this same cluster,
pointed at the same dev Mongo/Kafka/Redis rather than new ones. The EKS
cluster's `access_entries` (`ephemeral/main.tf`) and the IAM role from
`persistent/github-oidc.tf` are what let
`.github/workflows/pr-cleanup.yml` delete a PR's namespace automatically
on merge/close — nothing else in this Terraform is specific to that
feature; it's the same cluster either way.

## Product media (S3)

`persistent/media-bucket.tf` creates the bucket catalogue-service
stores product images in (`services/catalogue-service/infra/storage/s3-media-storage.ts`)
— named `${project_name}-catalogue-media`, in `persistent/` rather than
`ephemeral/` because images need to outlive every destroy of the EKS
cluster, same reasoning as the state bucket and ECR repos.

Unlike the state bucket, this one allows public `s3:GetObject` by
policy — `getPublicUrl()` builds a direct, unsigned URL to each
object, so the bucket needs to actually serve those reads. Uploads
still go only through a presigned PUT URL (`getUploadUrl()`); nothing
here lets an anonymous caller write to or list the bucket.

The bucket name is **not** wired to `k8s/30-catalogue-service.yaml`/
`k8s/base/catalogue-service.yaml`'s `STORAGE_BUCKET` automatically —
they're kept in sync by hand (both currently set to
`microservices-ecommerce-catalogue-media`, matching this file's
`bucket` argument). Change one, change the other; `terraform output
catalogue_media_bucket` from `persistent/` is the source of truth.

Catalogue-service still authenticates to this bucket with the same
static placeholder credentials it uses locally
(`k8s/30-catalogue-service.yaml`'s `catalogue-service-secrets` Secret)
— real IRSA-based access (letting the pod assume a role scoped to just
this bucket, no static credential at all) is the IRSA item already
listed below, now with a concrete bucket ARN to scope it to.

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
- **Automated apply or destroy on any schedule** — both are
  deliberately manual-only now; see "Bringing it up and down" and
  "Rebuild" above for why. A scheduled destroy (`idle-destroy.yml`,
  checking the Ingress's load balancer traffic via CloudWatch) existed
  briefly and was removed.
- **A tighter `cluster_endpoint_public_access_cidrs`** — wide open by
  default, which is a reasonable tradeoff for a cluster that's only ever
  up for a few hours at a time, not for anything longer-lived.
- **Building/pushing PR images to ECR** — `k8s/overlays/feature/render.sh`
  deploys whatever image reference it's given; nothing here builds or
  tags one per PR yet.
- **Restricting the shared delete-namespace RBAC to specific names** —
  Kubernetes RBAC can't express a name pattern, only a resource type,
  so the real scoping today is each IAM role's trust policy — see
  `k8s/96-namespace-cleanup-rbac.yaml`'s comment.
