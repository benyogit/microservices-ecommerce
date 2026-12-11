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

Finally, set the GitHub Actions repository variables the three
workflows need (Settings > Secrets and variables > Actions >
Variables):

```sh
terraform -chdir=persistent output -raw github_actions_pr_cleanup_role_arn
# -> set this as AWS_OIDC_ROLE_ARN

terraform -chdir=persistent output -raw github_actions_infra_lifecycle_role_arn
# -> set this as AWS_INFRA_LIFECYCLE_ROLE_ARN
```

## Bringing it up and down

Normally this is two button-presses, not commands — see "Rebuild" and
"Idle-destroy" below. The manual sequence they each automate:

```sh
cd ephemeral

# up
terraform apply

# get kubectl pointed at the new cluster (also printed as an output)
aws eks update-kubeconfig --name microservices-ecommerce-dev --region us-east-1

# install ingress-nginx — the AWS manifest (Service: type=LoadBalancer),
# not kind's from ../../k8s/README.md step 2. EKS provisions a Classic
# ELB for this automatically with no extra setup (AWS Load Balancer
# Controller not installed/needed for this), and that ELB is also what
# idle-destroy.yml watches for traffic — see "Idle-destroy" below.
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
# state to show for it — exactly the cost all of this exists to avoid.
kubectl delete namespace ingress-nginx --wait --timeout=120s
terraform destroy
```

## Rebuild

`.github/workflows/rebuild-cluster.yml` — `workflow_dispatch` only, run
by hand from the Actions tab right before you actually need the
cluster (a demo, an interview). Runs the full "up" sequence above:
`terraform apply`, install ingress-nginx, `kubectl apply -f k8s/`, and
prints the Ingress's hostname at the end.

Deliberately **not** on a schedule: idle-destroy exists to stop paying
for the cluster when nobody's using it, so an automatic rebuild would
just undo that saving on a timer, bringing the cluster up for hours
nobody looks at. You decide when it's worth paying for.

## Feature environments

`k8s/overlays/feature/` (see its own README) deploys a namespaced,
per-PR copy of catalogue-service/cart-service onto this same cluster,
pointed at the same dev Mongo/Kafka/Redis rather than new ones. The EKS
cluster's `access_entries` (`ephemeral/main.tf`) and the IAM role from
`persistent/github-oidc.tf` are what let
`.github/workflows/pr-cleanup.yml` delete a PR's namespace automatically
on merge/close — nothing else in this Terraform is specific to that
feature; it's the same cluster either way.

## Idle-destroy

`.github/workflows/idle-destroy.yml` runs hourly and tears the cluster
down itself once there's been genuinely no traffic for a while — for
whenever the app just isn't being used (a demo you forgot to tear
down, a quiet weekend), not only overnight.

What it checks: the Ingress's Classic ELB's `RequestCount` in
CloudWatch (`AWS/ELB` namespace), summed over a trailing window
(`IDLE_WINDOW_HOURS`, default 3h). Zero requests in that window
(`IDLE_REQUEST_THRESHOLD`, default 0) → delete `ingress-nginx` (so its
load balancer is deprovisioned properly — same ordering reason as
"Bringing it up and down" above) → `terraform destroy`. No signal at
all (no load balancer found, e.g. ingress-nginx was never installed)
is treated as "can't tell," not as "idle" — it skips rather than
guessing.

It authenticates via its own IAM role (`persistent/github-oidc.tf`'s
`github_actions_infra_lifecycle` — shared with rebuild-cluster.yml,
since apply and destroy need the identical permission set), separate
from the PR-cleanup role, because its job is categorically bigger:
deleting one PR's namespace vs. creating/destroying the entire VPC/EKS
cluster. That role's trust policy is scoped to this repo's own
workflow runs on `main` specifically — nothing else can assume it. Its
permission policy, by contrast, is genuinely broad within EC2/EKS/IAM
(tag-scoped to this project's resources where AWS supports that),
because that's what actually creating/destroying a VPC and EKS cluster
requires — no more than whoever's been running `terraform
apply`/`destroy` by hand already has, just on a timer now instead of a
person.

**This destroys; it does not rebuild.** Once CloudWatch has no load
balancer left to measure, there's no signal to detect "activity"
returning — bringing the cluster back up is the manual
`rebuild-cluster.yml` trigger above, by design (see "Rebuild" for why
this isn't also on a schedule).

**Disclosed limitation**: this hasn't been exercised against a real
`terraform apply`/`destroy` run — no Terraform CLI was available to
test with in the sandbox this was written in (see commit history for
the specifics). Treat the first live run of either workflow as a test
and watch it; the IAM policy is a reasonable-effort reconstruction of
what apply/destroy needs, not something verified end-to-end.

## Product media (S3)

`persistent/media-bucket.tf` creates the bucket catalogue-service
stores product images in (`services/catalogue-service/infra/storage/s3-media-storage.ts`)
— named `${project_name}-catalogue-media`, in `persistent/` rather than
`ephemeral/` because images need to outlive every nightly/idle destroy
of the EKS cluster, same reasoning as the state bucket and ECR repos.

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
- **Scheduled apply** — rebuild is deliberately manual-only; see
  "Rebuild" above for why.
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
