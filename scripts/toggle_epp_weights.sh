#!/usr/bin/env bash
# =============================================================================
# toggle_epp_weights.sh — Toggle EPP routing scorer weights for Lab 2
# Lets attendees reproduce the exact prefix-cache misconfiguration vs.
# cache-optimized routing contrast:
#   * misconfigured   -> prefix-cache-scorer omitted (queue=5, kv=1 only)
#   * balanced        -> queue=1, kv=1, prefix=1 (default)
#   * cache-optimized -> queue=1, kv=1, prefix=5 (strong prefix affinity)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

MODE=""
SLOT="a"
DRY_RUN_DIR=""

usage() {
  cat <<EOF
Usage: $(basename "$0") --mode <misconfigured|balanced|cache-optimized> [OPTIONS]

Options:
  --mode <name>       misconfigured | balanced | cache-optimized (required)
  --slot <a|b>        Target InferencePool slot (default: a)
  --ns <namespace>    Attendee namespace (default: \$NS or user-01)
  --user-tag <tag>    Unique attendee tag (default: \$NS)
  --dry-run <dir>     Render epp-values YAML to <dir> without running helm upgrade
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)     MODE="$2"; shift 2 ;;
    --slot)     SLOT="$2"; shift 2 ;;
    --ns)       export NS="$2"; shift 2 ;;
    --user-tag) export USER_TAG="$2"; shift 2 ;;
    --dry-run)  DRY_RUN_DIR="$2"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *)          echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

POOL_NAME="$([[ "${SLOT}" == "a" ]] && echo "${POOL_A_NAME}" || echo "${POOL_B_NAME}")"

OUT_DIR="${DRY_RUN_DIR:-$(mktemp -d)}"
mkdir -p "${OUT_DIR}"
if [[ -z "${DRY_RUN_DIR}" ]]; then
  trap 'rm -rf "${OUT_DIR}"' EXIT
fi

VALUES_FILE="${OUT_DIR}/epp-values-${MODE}.yaml"

case "$MODE" in
  misconfigured)
    # Intentionally disables prefix-cache-scorer so repeated-prefix traffic scatters across pods
    cat > "${VALUES_FILE}" <<EOF
provider:
  gke:
    autopilot: false
inferenceExtension:
  replicas: ${EPP_REPLICAS}
  monitoring:
    prometheus:
      enabled: true
  pluginsConfigFile: "plugins-v2-custom.yaml"
  pluginsCustomConfig:
    plugins-v2-custom.yaml: |
      apiVersion: inference.networking.x-k8s.io/v1alpha1
      kind: EndpointPickerConfig
      plugins:
      - type: queue-scorer
      - type: kv-cache-utilization-scorer
      - type: max-score-picker
        parameters:
          maxNumOfEndpoints: 1
      - type: single-profile-handler
      schedulingProfiles:
      - name: default
        plugins:
        - pluginRef: queue-scorer
          weight: 5
        - pluginRef: kv-cache-utilization-scorer
          weight: 1
        - pluginRef: max-score-picker
EOF
    ;;

  balanced|cache-optimized)
    PREFIX_W="$([[ "${MODE}" == "cache-optimized" ]] && echo 5 || echo 1)"
    cat > "${VALUES_FILE}" <<EOF
provider:
  gke:
    autopilot: false
inferenceExtension:
  replicas: ${EPP_REPLICAS}
  monitoring:
    prometheus:
      enabled: true
  pluginsConfigFile: "plugins-v2-custom.yaml"
  pluginsCustomConfig:
    plugins-v2-custom.yaml: |
      apiVersion: inference.networking.x-k8s.io/v1alpha1
      kind: EndpointPickerConfig
      plugins:
      - type: queue-scorer
      - type: kv-cache-utilization-scorer
      - type: prefix-cache-scorer
        parameters:
          hashBlockSize: ${EPP_HASH_BLOCK_SIZE}
          maxPrefixBlocksToMatch: ${EPP_MAX_PREFIX_BLOCKS}
          lruCapacityPerServer: ${EPP_LRU_CAPACITY}
      - type: max-score-picker
        parameters:
          maxNumOfEndpoints: 1
      - type: single-profile-handler
      schedulingProfiles:
      - name: default
        plugins:
        - pluginRef: queue-scorer
          weight: 1
        - pluginRef: kv-cache-utilization-scorer
          weight: 1
        - pluginRef: prefix-cache-scorer
          weight: ${PREFIX_W}
        - pluginRef: max-score-picker
EOF
    ;;

  *)
    echo "ERROR: Invalid --mode '${MODE}'. Choose: misconfigured | balanced | cache-optimized" >&2
    usage
    exit 1
    ;;
esac

if [[ -n "${DRY_RUN_DIR}" ]]; then
  echo "Dry-run complete (${MODE}). Rendered: ${VALUES_FILE}"
  exit 0
fi

echo "Updating InferencePool '${POOL_NAME}' EPP to mode='${MODE}' in namespace '${NS}'..."
helm upgrade --install "${POOL_NAME}" \
  --namespace "${NS}" \
  --version "${GAIE_VERSION}" \
  --set "inferencePool.modelServers.matchLabels.app=${POOL_NAME}" \
  --set provider.name=gke \
  oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool \
  -f "${VALUES_FILE}"

# Force EPP pod restart so the updated ConfigMap (plugins-v2-custom.yaml) is reloaded!
kubectl rollout restart "deployment/${POOL_NAME}-epp" -n "${NS}"
kubectl rollout status "deployment/${POOL_NAME}-epp" -n "${NS}" --timeout=180s
echo "EPP '${POOL_NAME}-epp' restarted and active in mode='${MODE}'!"
