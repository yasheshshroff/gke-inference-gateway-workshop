#!/usr/bin/env bash
# =============================================================================
# cleanup_lab1.sh — Safe attendee-scoped teardown for Lab 1 & Lab 2
# Removes ONLY resources tagged for $USER_TAG inside $NS (never touches other
# attendees' workloads, even inside a single shared namespace, and leaves the
# pre-provisioned shared Gateway & BBR untouched!).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ns)       export NS="$2"; shift 2 ;;
    --user-tag) export USER_TAG="$2"; shift 2 ;;
    *)          echo "Usage: $(basename "$0") [--ns user-01] [--user-tag u01]" >&2; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

echo "Cleaning up Lab 1 & 2 resources (NS=${NS}, USER_TAG=${USER_TAG})..."

kubectl delete job \
  "smoke-test-${USER_TAG}" \
  "benchmark-${USER_TAG}" \
  "prefix-bench-${USER_TAG}" \
  "ab-benchmark-${USER_TAG}" \
  -n "${NS}" --ignore-not-found=true

kubectl delete configmap \
  "benchmark-data-${USER_TAG}" \
  "ab-bench-script-${USER_TAG}" \
  -n "${NS}" --ignore-not-found=true

kubectl delete gcptrafficextension "my-model-armor-extension-${USER_TAG}" -n "${NS}" --ignore-not-found=true 2>/dev/null || true

kubectl delete httproute "${ROUTE_A_NAME}" "${ROUTE_B_NAME}" -n "${NS}" --ignore-not-found=true
if [[ "${GATEWAY_MODE}" == "per-user" ]]; then
  kubectl delete gateway "${GATEWAY_NAME}" -n "${NS}" --ignore-not-found=true
else
  echo "  -> Keeping pre-provisioned shared Gateway (${GATEWAY_NS}/${GATEWAY_NAME}) & BBR intact."
fi
kubectl delete inferenceobjective "${OBJ_A_NAME}" "${OBJ_B_NAME}" -n "${NS}" --ignore-not-found=true

helm uninstall "${POOL_A_NAME}" -n "${NS}" 2>/dev/null || true
helm uninstall "${POOL_B_NAME}" -n "${NS}" 2>/dev/null || true
if [[ "${GATEWAY_MODE}" == "per-user" ]]; then
  helm uninstall "${BBR_RELEASE}" -n "${NS}" 2>/dev/null || true
fi

kubectl delete hpa "${POOL_A_NAME}" "${POOL_B_NAME}" -n "${NS}" --ignore-not-found=true
kubectl delete svc "${POOL_A_NAME}" "${POOL_B_NAME}" "gradio-${USER_TAG}" -n "${NS}" --ignore-not-found=true
kubectl delete deploy "${POOL_A_NAME}" "${POOL_B_NAME}" "gradio-${USER_TAG}" "curl-client-${USER_TAG}" -n "${NS}" --ignore-not-found=true

echo "Cleanup complete for USER_TAG=${USER_TAG} in namespace ${NS}."
