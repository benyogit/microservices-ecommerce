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

Terraform doesn't provision anything inside the cluster (Kong, Istio,
the services themselves) — that stays `kubectl apply`/`helm install`,
same as the local `kind` setup in `../k8s/`. This repo's Terraform is
scoped to "does the AWS infrastructure exist," not "is the app running
on it" — with one exception: the EBS CSI driver (`aws_eks_addon.ebs_csi`
in `ephemeral/main.tf`) and its IRSA role are provisioned here, because
unlike Kong/Istio it needs an AWS-side IAM role to exist before
anything inside the cluster can use it.

## Bootstrap (one-time)

`persistent/` has nowhere to put its own state — it's the thing that
creates where state lives — so it's applied once with local state, by
hand, with your own AWS credentials (not any CI role — this is what
creates those).

`./scripts/bootstrap-persistent.sh` automates the whole sequence below:
`terraform init`/`apply` against `persistent/`, then `gh variable set`
for all three GitHub Actions repository variables the workflows need,
read straight from `persistent/`'s outputs. Needs `terraform`, the AWS
CLI (configured), and `gh` (authenticated, with permission to set
Actions variables on this repo). Pass `--yes` to skip Terraform's
interactive approval prompt.

The same thing by hand, if you'd rather not run a script against real
AWS sight-unseen:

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

Finally, set the GitHub Actions repository variables the workflows
need (Settings > Secrets and variables > Actions > Variables):

```sh
terraform -chdir=persistent output -raw github_actions_pr_cleanup_role_arn
# -> set this as AWS_OIDC_ROLE_ARN

terraform -chdir=persistent output -raw github_actions_infra_lifecycle_role_arn
# -> set this as AWS_INFRA_LIFECYCLE_ROLE_ARN

terraform -chdir=persistent output -raw github_actions_image_build_role_arn
# -> set this as AWS_IMAGE_BUILD_ROLE_ARN
```

**Disclosed limitation**: `persistent/` was written across several
sessions in a sandbox with no Terraform CLI, so none of it had actually
been applied to real AWS until this step runs — `build-and-push.yml`'s
first real run failed exactly this way (`AWS_IMAGE_BUILD_ROLE_ARN`
unset, so `configure-aws-credentials` had no role to assume). Running
this bootstrap (or the manual sequence above) against real AWS is what
resolves that, not a code change.

## Build and push

`.github/workflows/build-and-push.yml` — runs on every push to `main`
that touches `services/**`, independently of the cluster lifecycle
below. It builds all three service images, pushes each to ECR tagged
with the 12-character commit SHA (immutable — no `:latest`), then
rewrites `k8s/overlays/dev/kustomization.yaml`'s `images:` list with
those exact refs and commits that change back to `main`. It never
touches the cluster directly; see "GitOps (Argo CD)" below for what
picks that commit up.

This is a deliberate split from `rebuild-cluster.yml`: that workflow
used to build the images itself, triggered manually right before a
demo. Decoupling means `main` always has a fresh, deployable image
within a few minutes of merge, and the cluster's desired state (which
exact image is running) lives in git the whole time, not in whatever
`rebuild-cluster.yml` happened to compute the last time someone ran
it.

Uses its own IAM role (`AWS_IMAGE_BUILD_ROLE_ARN`), scoped to ECR
auth/push against just the three repos `persistent/` creates — see
`persistent/github-oidc.tf`'s comment on why this isn't folded into
`infra_lifecycle`'s broader role even though both trust the same
push-to-`main` claim. It has no cluster credentials at all — deploying
is Argo CD's job, not this workflow's.

**Disclosed limitation**: unverified — no Docker daemon was available
in the sandbox this was written in, so the build/push steps haven't
run for real. The `kustomization.yaml` rewrite step (plain Python
regex over the file, deliberately not a YAML-library round-trip that
would strip its comments) was run and checked against a local copy,
not against a real workflow run.

## GitOps (Argo CD)

`k8s/overlays/dev/` is no longer deployed by a `kubectl apply -k` step
in a workflow — it's synced by Argo CD, installed once per cluster by
`rebuild-cluster.yml` (`helm install argocd argo/argo-cd`) and told
what to track by `k8s/argocd/application.yaml` (an `Application`
pointed at this repo's `main` branch, path `k8s/overlays/dev`,
`automated: { prune: true, selfHeal: true }`). From then on, every
commit `build-and-push.yml` makes to that path gets picked up and
applied on its own — you don't need to re-run `rebuild-cluster.yml`
just because a new image landed.

Only the app layer (catalogue-service, cart-service, chatbot-service,
and the Istio canary `catalogue-service-v2`) is managed this way —
it's the one thing whose desired state (the image tag) actually
changes on every push. The namespace, Secret, storage class, Mongo/
Kafka/Redis, Kong, and Istio itself stay imperative `kubectl apply`/
`helm install` steps in `rebuild-cluster.yml`, same as before; moving
those under GitOps too would be a much bigger change than what this
was solving for.

`k8s/overlays/dev/kustomization.yaml`'s `images:` entries are checked
into git with the real ECR registry (account ID included) baked in —
a deliberate, narrow exception to this repo's "never hardcode the
account ID" rule elsewhere: GitOps's whole premise is that git holds
the complete, concrete desired state, so there's no later templating
step to defer it to. The account ID isn't a secret (every ARN exposes
it); the file starts with a `pending`/`pending.build-and-push.invalid`
placeholder that's only ever meant to be overwritten by
`build-and-push.yml`'s first run, so Argo CD's very first sync attempt
on a fresh cluster is expected to fail until that happens once.

**Disclosed limitation**: unverified like the rest of this — no live
cluster to install Argo CD on or watch actually sync in this sandbox.

## Bringing it up and down

Bringing it up is a button-press — see "Rebuild" below, which
automates everything here except the last two lines. Tearing it down
is still a manual command; nothing here does that automatically. The
full sequence, assuming `build-and-push.yml` has already pushed at
least one set of images and committed them into
`k8s/overlays/dev/kustomization.yaml` (see "Build and push" above):

```sh
cd ephemeral

# up
terraform apply
aws eks update-kubeconfig --name microservices-ecommerce-dev --region us-east-1

kubectl apply -f ../../k8s/00-namespace.yaml
kubectl create secret generic chatbot-service-secrets -n catalogue \
  --from-literal=ANTHROPIC_API_KEY=sk-ant-...
kubectl apply -f ../../k8s/eks/storage-class.yaml
kubectl apply -f ../../k8s/10-mongo.yaml -f ../../k8s/20-kafka.yaml -f ../../k8s/25-redis.yaml

# Kong (replaces ingress-nginx) and Istio — same Helm installs as
# ../../k8s/README.md's local steps 2-3, nothing AWS-specific about
# either
helm install kong kong/ingress -n kong --create-namespace --set controller.ingressClass=kong
helm install istio-base istio/base -n istio-system --create-namespace
helm install istiod istio/istiod -n istio-system --wait

# Argo CD — installed once, then it owns deploying/updating the app
# from k8s/overlays/dev/ on its own (see "GitOps (Argo CD)" above)
helm repo add argo https://argoproj.github.io/argo-helm
helm install argocd argo/argo-cd -n argocd --create-namespace --wait
kubectl apply -f ../../k8s/argocd/application.yaml

kubectl apply -f ../../k8s/kong/ -f ../../k8s/90-ingress.yaml -f ../../k8s/96-namespace-cleanup-rbac.yaml
kubectl apply -f ../../k8s/istio/peer-authentication.yaml -f ../../k8s/istio/catalogue-traffic-policy.yaml

# down — delete Kong's namespace FIRST. Its load balancer is an AWS
# resource that Kubernetes provisioned, not something Terraform created
# or tracks; destroying the VPC/cluster out from under it instead of
# letting the in-cluster controller deprovision it first leaves that
# load balancer orphaned, billing forever with nothing in any Terraform
# state to show for it.
kubectl delete namespace kong --wait --timeout=120s
terraform destroy
```

That's the full sequence `rebuild-cluster.yml` automates (except the
last two "down" lines, which stay manual) — see its actual steps for
the exact commands.

Nothing watches for idle time or tears this down on its own (that
existed briefly as a scheduled `idle-destroy.yml` workflow and was
removed — see "What's deliberately not here yet") — remember to run
the "down" half yourself when you're done with it.

## Rebuild

`.github/workflows/rebuild-cluster.yml` — `workflow_dispatch` only, run
by hand from the Actions tab right before you actually need the
cluster (a demo, an interview). Runs the full "up" sequence above:
`terraform apply`, install storage/Mongo/Kafka/Redis, install Kong and
Istio, install Argo CD and point it at `k8s/overlays/dev/` (which
deploys the app from whatever `build-and-push.yml` most recently
committed there), and apply the gateway/mesh config — then prints
every `LoadBalancer` Service in the `kong` namespace so you can find
the public address (the exact Service name depends on the installed
chart version — disclosed as unverified below, so this lists rather
than guesses one name). It does **not** build or push images, or
deploy the app's manifests directly, itself — see "Build and push" and
"GitOps (Argo CD)" above.

Needs one GitHub Actions repository **secret** (not a variable — this
one's sensitive) set beforehand: `ANTHROPIC_API_KEY`, a real Anthropic
API key, used to create `chatbot-service`'s Secret on the cluster. No
local/fake placeholder exists for this, same as the local `kind`
setup's equivalent manual step.

Deliberately manual: nothing here guesses when the cluster is worth
paying for, in either direction — you decide when to bring it up, and
you decide when to tear it down.

All these `kubectl`/`helm` steps need real cluster-level access, not
just the `namespace-cleanup` RBAC group pr-cleanup.yml relies on — see
`ephemeral/main.tf`'s `access_entries` comment for the
`AmazonEKSClusterAdminPolicy` grant that gives `infra_lifecycle` that,
explicitly, rather than relying on the EKS module's implicit
cluster-creator-admin behavior.

**Disclosed limitation**: this hasn't been exercised against a real
`terraform apply` run, or a real EKS cluster at all — no Terraform CLI
and no Docker daemon were available in the sandbox this (and the
Kong/Istio/EBS-CSI additions) were written in (see commit history for
the specifics). Treat the first live run as a real test, start to
finish: the IAM policy, the EBS CSI/IRSA wiring, and the Kong/Istio
installs are each a reasonable-effort reconstruction of what's needed,
not something watched working end-to-end.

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

## Storage (EBS CSI driver)

`aws_eks_addon.ebs_csi` + `module.ebs_csi_irsa` (`ephemeral/main.tf`)
install the EBS CSI driver and its IRSA role — without it, Mongo/
Kafka/Redis's `PersistentVolumeClaim`s (`k8s/10-mongo.yaml` etc.) have
no `StorageClass` to bind against at all. `k8s/eks/storage-class.yaml`
is what actually marks one default; it lives outside the flat `k8s/`
directory specifically so the shared `kubectl apply -f k8s/` command
(used by both `kind` and EKS) never applies it to `kind`, which has
its own working default `StorageClass` already and no EBS CSI driver
to satisfy this one.

Declared as a standalone `aws_eks_addon` resource rather than an entry
in `module.eks`'s own `cluster_addons` map (like coredns/kube-proxy/
vpc-cni) — seeded correctly, that would be a dependency cycle: the
addon needs `module.ebs_csi_irsa`'s role ARN, and that module needs
`module.eks`'s own OIDC provider ARN. Terraform can't resolve
`module.eks` depending on something that depends on `module.eks`.

## Gateway and mesh (Kong, Istio)

Same Kong (north-south: auth, rate limiting, routing) + Istio
(east-west: canary rollout, retries, circuit breaking, mTLS) setup as
the local `kind` cluster — see `k8s/README.md`'s "Gateway vs. mesh"
section for the full reasoning, including why mTLS is PERMISSIVE and
not STRICT (Kong has no sidecar). Nothing here is AWS-specific: same
Helm charts, same manifests under `k8s/kong/`/`k8s/istio/`. The only
EKS-specific piece is `k8s/eks/catalogue-service-v2.yaml` — the
Istio canary target's EKS counterpart to `k8s/istio/catalogue-service-v2.yaml`,
since it needs a real ECR image reference instead of kind's hardcoded
`:local`.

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
- **Building/pushing PR images to ECR** — unlike the main dev
  deployment (`build-and-push.yml` builds/pushes all three images on
  every push to `main`), `k8s/overlays/feature/render.sh` still
  deploys whatever image reference it's given; nothing builds or tags
  one per PR yet.
- **Restricting the shared delete-namespace RBAC to specific names** —
  Kubernetes RBAC can't express a name pattern, only a resource type,
  so the real scoping today is each IAM role's trust policy — see
  `k8s/96-namespace-cleanup-rbac.yaml`'s comment.
