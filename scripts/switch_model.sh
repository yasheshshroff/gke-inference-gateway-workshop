#!/usr/bin/env bash
# =============================================================================
# switch_model.sh — Live model switcher for Enterprise a3-megagpu-8g Workshop
# Swaps Pool A or Pool B (or switches a full PROFILE) behind the existing
# internal GKE Inference Gateway (gke-l7-rilb) without recreating the Gateway.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

SLOT=""
NEW_MODEL=""
NEW_TP=""
NEW_MIN=""
NEW_MAX=""
NEW_MAX_LEN=""
NEW_EPHEM_LIMIT=""
NEW_EXTRA_ARGS=""
NEW_PROFILE=""
DRY_RUN_DIR=""
SKIP_WAIT=false

usage() {
  cat <<EOF
Usage:
  # Switch a single model slot live (keeps Gateway IP & the other pool running):
  $(basename "$0") --slot <a|b> --model <hf-model-id> [OPTIONS]

  # Or switch BOTH pools to a predefined profile:
  $(basename "$0") --profile <fast|enterprise-prod|large-tp> [--ns user-01]

Options:
  --slot <a|b>            Which pool to swap (a = Pool A, b = Pool B)
  --model <hf-id>         Hugging Face model ID (checked against optional RESTRICTED_MODEL_PREFIXES)
  --tp <1|2|4|8>          Tensor-parallel size / GPUs per replica (default: current slot TP)
  --min <int>             HPA minReplicas (default: current slot min)
  --max <int>             HPA maxReplicas (default: current slot max)
  --max-len <int>             vLLM --max-model-len (default: 16384 for TP>=2, else 8192)
  --ephemeral-storage <size>  Container ephemeral-storage limit for HF weights (default: 100Gi, 200Gi for TP>=4)
  --extra-args "<flags>"      Space-separated extra vLLM CLI args
  --profile <name>        Switch entire profile (fast | enterprise-prod | large-tp | minimal-2gpu)
  --ns <namespace>        Target namespace (default: \$NS or user-01)
  --user-tag <tag>        Unique attendee tag for shared-NS runs (default: \$NS)
  --dry-run <dir>         Render updated YAML into <dir> without applying
  --skip-wait             Do not block waiting for rollout completion
  -h, --help              Show this help message

Examples:
  # Swap Pool B from Nemotron 4B to Gemma 4 26B-A4B MoE (TP=1, 2 replicas):
  $(basename "$0") --slot b --model google/gemma-4-26B-A4B-it --tp 1 --min 2 --max 2 --max-len 32768 --extra-args "--dtype=bfloat16 --enable-prefix-caching"

  # Swap Pool A to Gemma 4 31B Dense with 2-GPU NVLink TP=2:
  $(basename "$0") --slot a --model google/gemma-4-31B-it --tp 2 --min 1 --max 2 --max-len 32768 --extra-args "--dtype=bfloat16 --enable-prefix-caching"

  # Switch full workspace to the Enterprise production model pair:
  $(basename "$0") --profile enterprise-prod
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --slot)       SLOT="$2"; shift 2 ;;
    --model)      NEW_MODEL="$2"; shift 2 ;;
    --tp)         NEW_TP="$2"; shift 2 ;;
    --min)        NEW_MIN="$2"; shift 2 ;;
    --max)        NEW_MAX="$2"; shift 2 ;;
    --max-len)           NEW_MAX_LEN="$2"; shift 2 ;;
    --ephemeral-storage) NEW_EPHEM_LIMIT="$2"; shift 2 ;;
    --extra-args)        NEW_EXTRA_ARGS="$2"; shift 2 ;;
    --profile)    NEW_PROFILE="$2"; shift 2 ;;
    --ns)         export NS="$2"; shift 2 ;;
    --user-tag)   export USER_TAG="$2"; shift 2 ;;
    --dry-run)    DRY_RUN_DIR="$2"; shift 2 ;;
    --skip-wait)  SKIP_WAIT=true; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# Mode 1: Full profile switch delegates to deploy_lab1.sh (idempotent apply/upgrade)
if [[ -n "${NEW_PROFILE}" ]]; then
  ARGS=(--profile "${NEW_PROFILE}" --ns "${NS:-user-01}")
  [[ -n "${USER_TAG:-}" ]] && ARGS+=(--user-tag "${USER_TAG}")
  [[ -n "${DRY_RUN_DIR}" ]] && ARGS+=(--dry-run "${DRY_RUN_DIR}")
  [[ "${SKIP_WAIT}" == "true" ]] && ARGS+=(--skip-wait)
  exec "${SCRIPT_DIR}/deploy_lab1.sh" "${ARGS[@]}"
fi

# Mode 2: Single-slot live swap
if [[ "${SLOT}" != "a" && "${SLOT}" != "b" ]]; then
  echo "ERROR: Specify --slot a|b (or --profile <name>)." >&2
  usage
  exit 1
fi

if [[ -z "${NEW_MODEL}" ]]; then
  echo "ERROR: Specify --model <hf-model-id>." >&2
  exit 1
fi

# Optional Enterprise model-origin compliance guardrail
# Set RESTRICTED_MODEL_PREFIXES (pipe-delimited org prefixes) in config.env or env to enforce allow/deny rules.
if [[ -n "${RESTRICTED_MODEL_PREFIXES:-}" && "${NEW_MODEL,,}" =~ ^(${RESTRICTED_MODEL_PREFIXES})/ ]]; then
  echo "ERROR: '${NEW_MODEL}' is blocked by enterprise model-origin policy (RESTRICTED_MODEL_PREFIXES)." >&2
  exit 1
fi

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

if [[ "${SLOT}" == "a" ]]; then
  POOL_NAME="${POOL_A_NAME}"
  ROUTE_NAME="${ROUTE_A_NAME}"
  TP="${NEW_TP:-${MODEL_A_TP}}"
  MIN_REP="${NEW_MIN:-${MODEL_A_MIN_REPLICAS}}"
  MAX_REP="${NEW_MAX:-${MODEL_A_MAX_REPLICAS}}"
  OTHER_PEAK=$(( MODEL_B_TP * MODEL_B_MAX_REPLICAS ))
else
  POOL_NAME="${POOL_B_NAME}"
  ROUTE_NAME="${ROUTE_B_NAME}"
  TP="${NEW_TP:-${MODEL_B_TP}}"
  MIN_REP="${NEW_MIN:-${MODEL_B_MIN_REPLICAS}}"
  MAX_REP="${NEW_MAX:-${MODEL_B_MAX_REPLICAS}}"
  OTHER_PEAK=$(( MODEL_A_TP * MODEL_A_MAX_REPLICAS ))
fi

if [[ -z "${NEW_MAX_LEN}" ]]; then
  if (( TP >= 2 )); then
    MAX_LEN=16384
  else
    MAX_LEN=8192
  fi
else
  MAX_LEN="${NEW_MAX_LEN}"
fi

# Scale host CPU/RAM/SHM/ephemeral-storage sensibly with TP on a3-megagpu-8g
CPU=$(( TP * 8 ))
MEM="$(( TP * 64 ))Gi"
SHM="$(( TP * 16 ))Gi"
if [[ -n "${NEW_EPHEM_LIMIT}" ]]; then
  EPHEM_LIMIT="${NEW_EPHEM_LIMIT}"
elif (( TP >= 4 )); then
  EPHEM_LIMIT="200Gi"
else
  EPHEM_LIMIT="100Gi"
fi

# Enforce per-user 8-GPU ceiling (live cluster check if not dry-run)
if [[ -z "${DRY_RUN_DIR}" ]]; then
  OTHER_POOL="$([[ "${SLOT}" == "a" ]] && echo "${POOL_B_NAME}" || echo "${POOL_A_NAME}")"
  LIVE_OTHER_MAX="$(kubectl get hpa "${OTHER_POOL}" -n "${NS}" -o jsonpath='{.spec.maxReplicas}' 2>/dev/null || echo 0)"
  LIVE_OTHER_TP="$(kubectl get deploy "${OTHER_POOL}" -n "${NS}" -o jsonpath='{.spec.template.spec.containers[0].resources.limits.nvidia\.com/gpu}' 2>/dev/null || echo 0)"
  if (( LIVE_OTHER_MAX > 0 && LIVE_OTHER_TP > 0 )); then
    OTHER_PEAK=$(( LIVE_OTHER_MAX * LIVE_OTHER_TP ))
  fi
fi

THIS_PEAK=$(( TP * MAX_REP ))
TOTAL_PEAK=$(( THIS_PEAK + OTHER_PEAK ))

echo "[Live Model Switch | NS=${NS} | Slot=${SLOT^^} (${POOL_NAME})]"
echo "  New model:  ${NEW_MODEL}"
echo "  TP / Replicas: TP=${TP}, min=${MIN_REP} -> max=${MAX_REP} (peak ${THIS_PEAK} GPUs)"
echo "  Other pool peak: ${OTHER_PEAK} GPUs | Combined peak: ${TOTAL_PEAK} / ${MAX_USER_GPUS} GPUs"

if (( TOTAL_PEAK > MAX_USER_GPUS )); then
  echo "ERROR: Combined peak GPUs (${TOTAL_PEAK}) exceeds quota (${MAX_USER_GPUS})." >&2
  echo "       Scale down the other slot first or reduce --max / --tp." >&2
  exit 1
fi

OUT_DIR="${DRY_RUN_DIR:-$(mktemp -d)}"
mkdir -p "${OUT_DIR}"
if [[ -z "${DRY_RUN_DIR}" ]]; then
  trap 'rm -rf "${OUT_DIR}"' EXIT
fi

NODEPOOL_LINE="$(node_pool_selector_yaml)"
EXTRA_YAML="$(extra_args_to_yaml "${NEW_EXTRA_ARGS}")"
KUEUE_DEPLOY_LABELS="$(kueue_labels_yaml "${KUEUE_LOCAL_QUEUE}" "    ")"
PARENT_REF_YAML="$(gateway_parent_ref_yaml)"
SERVED_NEW_MODEL="$(served_model_name_for "${NEW_MODEL}")"

cat > "${OUT_DIR}/switch_slot_${SLOT}.yaml" <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${POOL_NAME}
  namespace: ${NS}
  labels:
    app: ${POOL_NAME}
    workshop: enterprise-a3-mega
    workshop-user: ${USER_TAG}
${KUEUE_DEPLOY_LABELS}
spec:
  replicas: ${MIN_REP}
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app: ${POOL_NAME}
  template:
    metadata:
      labels:
        app: ${POOL_NAME}
        workshop-user: ${USER_TAG}
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/path: "/metrics"
        prometheus.io/port: "8000"
    spec:
      serviceAccountName: default
      containers:
        - name: inference-server
          image: ${VLLM_IMAGE}
          resources:
            requests:
              cpu: "${CPU}"
              memory: "${MEM}"
              ephemeral-storage: "20Gi"
              nvidia.com/gpu: "${TP}"
            limits:
              cpu: "${CPU}"
              memory: "${MEM}"
              ephemeral-storage: "${EPHEM_LIMIT}"
              nvidia.com/gpu: "${TP}"
          args:
            - --model=${NEW_MODEL}
            - --served-model-name=${SERVED_NEW_MODEL}
            - --tensor-parallel-size=${TP}
            - --max-model-len=${MAX_LEN}
            - --gpu-memory-utilization=0.85
${EXTRA_YAML}
          env:
            - name: HUGGING_FACE_HUB_TOKEN
              valueFrom:
                secretKeyRef:
                  name: hf-secret
                  key: hf_api_token
          volumeMounts:
            - mountPath: /dev/shm
              name: dshm
          ports:
            - containerPort: 8000
              name: http
              protocol: TCP
          lifecycle:
            preStop:
              sleep:
                seconds: 30
          livenessProbe:
            httpGet:
              path: /health
              port: http
              scheme: HTTP
            periodSeconds: 5
            successThreshold: 1
            failureThreshold: 5
            timeoutSeconds: 2
          readinessProbe:
            httpGet:
              path: /health
              port: http
              scheme: HTTP
            periodSeconds: 5
            successThreshold: 1
            failureThreshold: 3
            timeoutSeconds: 2
          startupProbe:
            failureThreshold: 360
            initialDelaySeconds: 10
            periodSeconds: 5
            httpGet:
              path: /health
              port: http
              scheme: HTTP
      volumes:
        - name: dshm
          emptyDir:
            medium: Memory
            sizeLimit: ${SHM}
      nodeSelector:
        cloud.google.com/gke-accelerator: ${GPU_ACCELERATOR}
${NODEPOOL_LINE}
      affinity:
        podAffinity:
          preferredDuringSchedulingIgnoredDuringExecution:
            - weight: 100
              podAffinityTerm:
                labelSelector:
                  matchLabels:
                    workshop-user: ${USER_TAG}
                topologyKey: kubernetes.io/hostname
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: ${POOL_NAME}
  namespace: ${NS}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: ${POOL_NAME}
  minReplicas: ${MIN_REP}
  maxReplicas: ${MAX_REP}
  behavior:
    scaleDown:
      stabilizationWindowSeconds: ${HPA_SCALEDOWN_STABILIZATION_SEC}
  metrics:
    - type: External
      external:
        metric:
          name: prometheus.googleapis.com|inference_pool_average_kv_cache_utilization|gauge
          selector:
            matchLabels:
              metric.labels.name: ${POOL_NAME}
        target:
          type: AverageValue
          averageValue: ${HPA_KV_CACHE_TARGET}
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${ROUTE_NAME}
  namespace: ${NS}
spec:
  parentRefs:
${PARENT_REF_YAML}
  rules:
    - matches:
        - headers:
            - type: Exact
              name: X-Gateway-Model-Name
              value: ${SERVED_NEW_MODEL}
          path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: ${POOL_NAME}
          group: inference.networking.k8s.io
          kind: InferencePool
EOF

if [[ -n "${DRY_RUN_DIR}" ]]; then
  echo "Dry-run complete (${GATEWAY_MODE} gateway mode). Rendered: ${DRY_RUN_DIR}/switch_slot_${SLOT}.yaml"
  exit 0
fi

# Apply with Recreate strategy so old GPU pods release before new ones request GPUs
echo "Applying updated Deployment, HPA, and HTTPRoute (${ROUTE_NAME})..."
kubectl apply -f "${OUT_DIR}/switch_slot_${SLOT}.yaml"

if [[ "${SKIP_WAIT}" == "false" ]]; then
  echo "Waiting for ${POOL_NAME} rollout (Recreate avoids exceeding your ${MAX_USER_GPUS}-GPU quota)..."
  kubectl rollout status "deployment/${POOL_NAME}" -n "${NS}" --timeout=900s
fi

GW_IP="$(kubectl get "gateway/${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || echo '<pending>')"
echo ""
echo "Switch complete! Test your new model via the job-based smoke test (no kubectl exec needed):"
echo "  ./scripts/smoke_test_job.sh --ns ${NS} --user-tag ${USER_TAG} --model ${SERVED_NEW_MODEL}"
