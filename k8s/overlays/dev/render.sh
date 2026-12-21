#!/usr/bin/env bash
# Stamps out the real dev deployment of catalogue-service/cart-service/
# chatbot-service onto the EKS cluster — same role as
# ../feature/render.sh, but for the one persistent dev namespace
# instead of a namespace per PR, so there's no namespace placeholder to
# substitute, just image references.
#
# Usage:
#   ./render.sh <catalogue-image> <cart-image> <chatbot-image> [--apply]
#
#   <*-image>  full image ref, e.g.
#     905418326894.dkr.ecr.us-east-1.amazonaws.com/catalogue-service:abc1234
#   --apply    actually apply (kubectl must already point at the
#              target cluster). Without it, the rendered manifests are
#              printed to stdout instead — review before applying.
#
# Does NOT create the `catalogue` namespace or the chatbot-service-secrets
# Secret — both are expected to already exist (see
# ../../../terraform/README.md's EKS section).
set -euo pipefail

catalogue_image="${1:?usage: render.sh <catalogue-image> <cart-image> <chatbot-image> [--apply]}"
cart_image="${2:?missing cart-service image}"
chatbot_image="${3:?missing chatbot-service image}"
apply="${4:-}"

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
k8s_root="$(cd "${script_dir}/../.." && pwd)"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT
cp -r "${k8s_root}/base" "${k8s_root}/overlays" "$workdir"/

overlay_dir="${workdir}/overlays/dev"
sed -i \
  -e "s#__IMAGE_CATALOGUE__#${catalogue_image}#g" \
  -e "s#__IMAGE_CART__#${cart_image}#g" \
  -e "s#__IMAGE_CHATBOT__#${chatbot_image}#g" \
  "${overlay_dir}/patch-catalogue-service.yaml" \
  "${overlay_dir}/patch-cart-service.yaml" \
  "${overlay_dir}/patch-chatbot-service.yaml"

if [ "$apply" = "--apply" ]; then
  kubectl apply -k "$overlay_dir"
else
  kubectl kustomize "$overlay_dir"
fi
