# Feature environments

A namespaced copy of catalogue-service + cart-service for one PR,
deployed onto the same EKS cluster as `dev` — not a whole second
environment. Mongo, Kafka, and Redis are **not** duplicated; the
feature environment's services point at the same ones `dev` uses (the
`catalogue` namespace), just scoped so they can't collide with dev's
data or another PR's:

| Shared resource | How this PR's copy stays isolated |
| ---------------- | ---------------------------------- |
| Mongo            | Separate database name: `catalogue-<pr-number>` (same Mongo server) |
| Kafka topics     | Separate topic names: `catalogue.product.<pr-number>`, etc. |
| Redis            | Key prefix: `<pr-number>:` (see `CART_KEY_PREFIX` in `cart-service/README.md`) |

`catalogue-service` and `cart-service` themselves *are* real,
separate copies in this PR's own namespace — that's the point, you're
testing this PR's code, not dev's.

## Layout

- `../../base/` — namespace-agnostic `catalogue-service`/`cart-service`
  manifests (ConfigMap, Secret, Deployment, Service). Not applied
  directly; only ever built through this overlay.
- `kustomization.yaml`, `patch-*.yaml` — this overlay. Contains
  placeholders (`__PR_NAMESPACE__`, `__PR__`, `__IMAGE_CATALOGUE__`,
  `__IMAGE_CART__`) rather than real values — `render.sh` substitutes
  them into a throwaway copy, never into these committed files.

## Usage

```sh
# Render only (prints manifests, doesn't touch the cluster) — review
# before applying:
./render.sh 123 \
  <account-id>.dkr.ecr.us-east-1.amazonaws.com/catalogue-service:pr-123 \
  <account-id>.dkr.ecr.us-east-1.amazonaws.com/cart-service:pr-123

# Actually create the namespace and apply, once you trust the output —
# kubectl must already point at the target cluster
# (aws eks update-kubeconfig --name microservices-ecommerce-dev):
./render.sh 123 \
  <account-id>.dkr.ecr.us-east-1.amazonaws.com/catalogue-service:pr-123 \
  <account-id>.dkr.ecr.us-east-1.amazonaws.com/cart-service:pr-123 \
  --apply
```

The images referenced need to already exist in ECR — building and
pushing them (e.g. a CI step tagging an image `pr-<number>` on each
push to the PR branch) isn't built yet; this just deploys whatever
image reference you give it.

## Teardown

```sh
kubectl delete namespace pr-123
```

`.github/workflows/pr-cleanup.yml` runs exactly this, automatically, the
moment the PR closes (merged or not) — see `../../README.md` and
`../../../terraform/README.md` for how it authenticates
(AWS OIDC, no stored credentials) and what it's allowed to do (delete
Namespace objects, nothing else).

If that workflow ever fails to fire, nothing lingers indefinitely: the
whole EKS cluster this runs against is itself destroyed and rebuilt
every night (`../../../terraform/README.md`), so an orphaned feature
namespace is gone by the next morning regardless.
