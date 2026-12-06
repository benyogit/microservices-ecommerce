#!/usr/bin/env bash
# Stamps out (or deletes) a namespaced copy of catalogue-service +
# cart-service for one PR's feature environment, pointed at the shared
# dev Mongo/Kafka/Redis in the `catalogue` namespace rather than new
# ones — see ../../../terraform/README.md and this folder's README.md
# for why.
#
# Usage:
#   ./render.sh <pr-number> <catalogue-image> <cart-image> [--apply]
#
#   <pr-number>         e.g. 123 — becomes namespace "pr-123"
#   <catalogue-image>/<cart-image>   full image ref, e.g.
#     905418326894.dkr.ecr.us-east-1.amazonaws.com/catalogue-service:pr-123
#   --apply             actually create the namespace and apply (kubectl
#                        must already point at the target cluster).
#                        Without it, the rendered manifests are printed
#                        to stdout instead — review before applying.
#
# To tear down a feature environment: `kubectl delete namespace pr-123`
# (this is what .github/workflows/pr-cleanup.yml runs on PR close/merge).
set -euo pipefail

pr_number="${1:?usage: render.sh <pr-number> <catalogue-image> <cart-image> [--apply]}"
catalogue_image="${2:?missing catalogue-service image}"
cart_image="${3:?missing cart-service image}"
apply="${4:-}"

namespace="pr-${pr_number}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
k8s_root="$(cd "${script_dir}/../.." && pwd)"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
cp -r "${k8s_root}/base" "${k8s_root}/overlays" "$workdir"/

overlay_dir="${workdir}/overlays/feature"
sed -i \
  -e "s#__PR_NAMESPACE__#${namespace}#g" \
  -e "s#__PR__#${pr_number}#g" \
  -e "s#__IMAGE_CATALOGUE__#${catalogue_image}#g" \
  -e "s#__IMAGE_CART__#${cart_image}#g" \
  "${overlay_dir}/kustomization.yaml" \
  "${overlay_dir}/patch-catalogue-service.yaml" \
  "${overlay_dir}/patch-cart-service.yaml"

if [ "$apply" = "--apply" ]; then
  kubectl create namespace "$namespace" --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -k "$overlay_dir"
else
  kubectl kustomize "$overlay_dir"
fi
