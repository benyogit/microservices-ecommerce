# microservices-ecommerce

Top-level layout — one concern per folder:

- **`services/`** — all application code and its local orchestration: the
  services themselves, the shared `packages/` they depend on, and
  `docker-compose.yml` for running the whole stack locally
- **`k8s/`** — Kubernetes manifests for running the stack on a local
  `kind` cluster
- **`terraform/`** — AWS infrastructure for running the stack on EKS,
  split into a `persistent/` root (state backend, ECR) and an
  `ephemeral/` root (VPC, EKS cluster, node group) meant to be destroyed
  nightly and rebuilt each morning to avoid paying for an idle cluster

See [`services/README.md`](services/README.md) for the services
themselves, local dev setup, and the npm workspaces layout.

## Local Kubernetes

[`k8s/`](k8s/README.md) — runs the stack on a local `kind` cluster behind
an `ingress-nginx` gateway. Free, local, spin up/down on demand.

## Cloud (EKS)

[`terraform/`](terraform/README.md) — provisions the same stack's
infrastructure on AWS EKS. Deliberately destroyed and rebuilt every day
rather than left running, since an idle EKS control plane and NAT Gateway
both bill by the hour regardless of load.
