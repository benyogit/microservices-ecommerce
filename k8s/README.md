# Local Kubernetes

Runs `catalogue-service`, `cart-service`, and `chatbot-service` (+
Mongo, Kafka, Redis) on a local [kind](https://kind.sigs.k8s.io/)
cluster, fronted by [Kong](https://docs.konghq.com/kubernetes-ingress-controller/)
as the API gateway (auth, rate limiting, routing) and meshed with
[Istio](https://istio.io/) for traffic management between services
(canary rollout, retries, circuit breaking, mTLS). Entirely free and
local — nothing here talks to a cloud provider. Spin the cluster up
when you want to demo it, delete it when you're done (see Teardown).

Kubernetes itself has no built-in API gateway — `Ingress` is just a
routing spec (host/path -> Service). Kong is the piece that actually
reads it and does the routing/auth/rate-limiting, which is why it's
installed separately below rather than being part of "Kubernetes"
itself. Istio is a separate concern from the gateway: it manages
traffic *between* services inside the cluster (east-west), not traffic
coming in from outside (north-south, Kong's job) — see the
"Gateway vs. mesh" section below for why both exist here rather than
just one.

**Disclosed limitation**: none of this (Kong, Istio, the canary split,
the JWT/rate-limit plugins) has been run against a live cluster — no
Docker daemon is available in the sandbox this was written in, the
same gap disclosed for every other Docker/kind-dependent piece of this
repo. The manifests are correct to the best of a careful read of each
tool's docs, not something watched working end-to-end. Treat the first
real `kind create cluster` run here as the actual test.

## Prerequisites

- [Docker](https://docs.docker.com/get-docker/)
- [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation)
- [kubectl](https://kubernetes.io/docs/tasks/tools/#kubectl)
- [Helm](https://helm.sh/docs/intro/install/) — installs both Kong and Istio below

## 1. Create the cluster

```
kind create cluster --config k8s/kind-config.yaml
```

`kind-config.yaml` maps host ports 80/443 into the cluster and labels the
node `ingress-ready`, per kind's own
[Ingress guide](https://kind.sigs.k8s.io/docs/user/ingress/).

## 2. Install Kong

```
helm repo add kong https://charts.konghq.com
helm repo update
helm install kong kong/ingress -n kong --create-namespace \
  --set controller.ingressClass=kong
kubectl wait --namespace kong \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/instance=kong \
  --timeout=180s
```

(Check [Kong's Helm chart docs](https://docs.konghq.com/kubernetes-ingress-controller/latest/install/)
if this has moved — Kong's chart/CRD names have shifted across major
versions before.) DB-less mode (the chart's default) — no Postgres to
run for this; plugin/consumer config lives entirely in the
`KongPlugin`/`KongConsumer`/`Secret` manifests under `k8s/kong/`,
applied in step 4 along with everything else.

## 3. Install Istio

```
helm repo add istio https://istio-release.storage.googleapis.com/charts
helm repo update
helm install istio-base istio/base -n istio-system --create-namespace
helm install istiod istio/istiod -n istio-system --wait
```

No separate `istio-ingressgateway` install — Kong is the ingress here,
not Istio's own gateway. `istiod` alone is enough for sidecar injection
and the mesh traffic rules in `k8s/istio/`.

## 4. Build and load the service images

`kind` doesn't pull from a registry — each image has to be loaded
directly into the cluster's nodes. Run these from the **`services/`
folder**, not the repo root: `catalogue-service`/`cart-service` depend on
the `packages/event-bus` workspace package, which lives alongside them
under `services/`, so the build context has to be that folder, not each
service's own subfolder (`chatbot-service` doesn't depend on it, but
shares the same workspace root — see its own README).

```
cd services
docker build --target production -f catalogue-service/Dockerfile -t catalogue-service:local .
docker build --target production -f cart-service/Dockerfile -t cart-service:local .
docker build --target production -f chatbot-service/Dockerfile -t chatbot-service:local .
kind load docker-image catalogue-service:local
kind load docker-image cart-service:local
kind load docker-image chatbot-service:local
```

Re-run the build+load steps for a service after any code change in it —
there's no hot reload here, unlike `docker-compose.yml` (this setup
mirrors a production deploy, not local dev).

## 5. Create the chatbot-service secret

There's no fake/local placeholder for this one, unlike
catalogue-service's AWS credentials — the Anthropic API has no offline
mock:

```
kubectl create namespace catalogue --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic chatbot-service-secrets \
  --namespace catalogue \
  --from-literal=ANTHROPIC_API_KEY=sk-ant-... \
  --dry-run=client -o yaml | kubectl apply -f -
```

## 6. Apply the manifests

```
kubectl apply -f k8s/
```

(Numbered filenames so this single command works — the namespace lands
first, everything else can retry against it. To apply one service's
manifest on its own instead: `kubectl apply -f k8s/00-namespace.yaml -f k8s/35-cart-service.yaml`
etc. `k8s/kong/` and `k8s/istio/` aren't picked up by this flat glob —
apply them explicitly: `kubectl apply -f k8s/kong/ -f k8s/istio/`.)

Existing pods from before Kong/Istio existed won't have an istio-proxy
sidecar — the injection label on the namespace
(`00-namespace.yaml`) only applies to pods created *after* it's set.
`kubectl rollout restart deployment -n catalogue` after the first apply
if you're updating an already-running cluster rather than starting
fresh.

Watch it come up:

```
kubectl get pods -n catalogue -w
```

Every app pod should show `2/2` containers ready (the app container
plus istio-proxy) once the sidecar's injected; Mongo/Kafka/Redis stay
`1/1` — they're explicitly excluded (see each manifest's
`sidecar.istio.io/inject: "false"` annotation).

catalogue-service runs as two Deployments now —
`catalogue-service` (`version: v1`, 2 replicas) and
`catalogue-service-v2` (`version: v2`, 1 replica, same image for now)
— both behind the one `catalogue-service` Service. See "Canary rollout"
below for why.

## 7. Get a test token

Kong's `jwt-auth` plugin (`k8s/kong/jwt-plugin.yaml`) rejects any
request with no valid `Authorization: Bearer` token — mint one signed
with the same demo secret that plugin's `KongConsumer` credential uses:

```
node k8s/kong/mint-test-jwt.js
```

There's no real identity provider behind this — see
`k8s/kong/jwt-plugin.yaml`'s comment for why that's a disclosed
stand-in, not an oversight, and what swapping in a real one (Cognito,
Auth0, ...) would mean.

## 8. Try it

```
TOKEN=$(node k8s/kong/mint-test-jwt.js)

curl http://localhost/catalogue/health
# -> 401, no token
curl -H "Authorization: Bearer $TOKEN" http://localhost/catalogue/health
# -> 200

curl -H "Authorization: Bearer $TOKEN" http://localhost/catalogue/products
curl -H "Authorization: Bearer $TOKEN" -H "X-User-Id: demo-user" http://localhost/cart
curl -H "Authorization: Bearer $TOKEN" -X POST http://localhost/chat \
  -H "Content-Type: application/json" \
  -d '{"sessionId":"demo-session","message":"do you have anything under $20?"}'
```

`catalogue-service`'s routes need the `/catalogue` prefix stripped
before forwarding (its own routes are `/products`/`/categories`, no
`/catalogue` of their own); `cart-service` and `chatbot-service` mount
their routes *at* `/cart` and `/chat` respectively, so those prefixes
must reach them unchanged — `k8s/90-ingress.yaml`'s comment covers this
in full, including a real bug in the previous ingress-nginx config
(stripping all three paths uniformly, which would have broken
`cart-service`/`chatbot-service`) caught while building this.

`cart-service` still requires `X-User-Id` on `/cart*` itself (see its
README) — Kong validates the JWT is genuine but doesn't yet forward a
derived user-id header from it, so the client still sends that header
directly for now (see `k8s/kong/jwt-plugin.yaml`'s comment).

Send more than 20 requests to any path within a minute and the
`rate-limiting-example` plugin (`k8s/kong/rate-limiting-plugin.yaml`)
starts returning `429`.

## Canary rollout

`k8s/istio/catalogue-traffic-policy.yaml`'s `VirtualService` splits
calls *from cart-service and chatbot-service to catalogue-service*
90/10 between the `v1` and `v2` Deployments (`k8s/30-catalogue-service.yaml`
and `k8s/istio/catalogue-service-v2.yaml`) — this is east-west traffic,
invisible from outside the cluster; Kong and the curl commands above
always just hit "catalogue-service" either way. Watch it happen by
checking which pod handled a request — e.g. add a temporary log line
distinguishing v1/v2, or scale `v1` to 0 replicas and watch every call
start landing on `v2`.

To shift more traffic to `v2`: edit the `weight` values in that
`VirtualService` and `kubectl apply` it again — no redeploy of either
Deployment needed. Once `v2` is fully trusted, delete the `v1`
Deployment and collapse the `VirtualService`/`DestinationRule` back to
a single destination (or delete them — a plain Service with one
Deployment needs no Istio routing rule at all).

The same `DestinationRule` also sets circuit breaking
(`outlierDetection`) and the `VirtualService` sets automatic retries —
both apply to every call into catalogue-service, v1 or v2, independent
of the canary split.

## Gateway vs. mesh

Kong (north-south: auth, rate limiting, routing for traffic entering
the cluster) and Istio (east-west: canary, retries, circuit breaking,
mTLS for traffic between services already inside it) solve different
problems — see the conversation that led here for the fuller reasoning
on why both exist rather than picking one. Concretely: Kong has no
idea `catalogue-service` is backed by two Deployments; Istio has no
opinion on whether a request arriving at the edge carries a valid JWT.

mTLS between services is **PERMISSIVE**, not **STRICT**
(`k8s/istio/peer-authentication.yaml`) — Kong itself has no sidecar, so
STRICT would reject Kong's plaintext proxied requests into every
service. Istio already auto-encrypts sidecar-to-sidecar traffic
(cart-service/chatbot-service -> catalogue-service) by default even
under PERMISSIVE; turning on STRICT is a real next step, but only once
Kong itself is onboarded into the mesh (or fronted by an Istio Gateway
for mesh-internal ingress) — not attempted here.

## Teardown

```
kind delete cluster --name catalogue
```

Deletes everything — no lingering cost, nothing left running. Recreate
from step 1 whenever you want to demo it again.

## Feature environments (EKS only)

[`overlays/feature/`](overlays/feature/README.md) stamps out a
namespaced copy of catalogue-service + cart-service per PR, on the real
EKS cluster (`../terraform/`) — pointed at the same dev Mongo/Kafka/Redis
rather than new ones, and deleted automatically when the PR closes. Not
applicable to this local `kind` setup, which already throws the whole
cluster away between demos.

## Also on EKS

Kong and Istio are ported to the real EKS cluster too — same Helm
charts, same manifests under `k8s/kong/`/`k8s/istio/` — see
`../terraform/README.md`'s "Gateway and mesh" section. The one thing
that's EKS-specific rather than shared: `k8s/eks/` holds the pieces
`kind` doesn't need at all (a `StorageClass`, since `kind` ships its
own default one and EKS doesn't) or needs a different version of
(`catalogue-service-v2.yaml`, which takes a real ECR image reference
instead of this folder's hardcoded `:local`). `k8s/kong/`'s demo JWT
secret is still exactly that — a demo stand-in — on EKS too; nothing
about porting it over made it a real identity provider.

One more EKS-only difference: on `kind` the app is just `kubectl
apply -f k8s/` (step 6 above). On EKS it's deployed and kept up to
date by Argo CD instead — see `../terraform/README.md`'s "GitOps
(Argo CD)" section for why and how.
