#!/usr/bin/env bash
# =============================================================================
# deploy_lab1.sh — Deploy Lab 1 (Enterprise GKE Standard a3-megagpu-8g)
#   * vLLM OpenAI-compatible inference engine (H100 Mega 80GB)
#   * Supports GATEWAY_MODE=shared (default: pre-provisioned by Enterprise Platform)
#     OR GATEWAY_MODE=per-user (creates Gateway + BBR in $NS)
#   * Kueue labels (kueue.x-k8s.io/queue-name) on Deployments
#   * Internal L7 Gateway (gke-l7-rilb) default
#   * Supports --dry-run <dir> to render manifests without applying
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN_DIR=""
SKIP_WAIT=false
WITH_CURL_POD=false

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --profile <name>         Override PROFILE (fast | enterprise-prod | large-tp | minimal-2gpu | custom)
  --ns <namespace>         Override attendee namespace (default: user-01)
  --user-tag <tag>         Unique attendee tag for shared-namespace runs (default: \$NS)
  --gateway-mode <mode>    shared (default, pre-provisioned) | per-user
  --kueue-queue <name>     Override KUEUE_LOCAL_QUEUE (use "" to disable label)
  --with-curl-pod          Also deploy optional curl-client pod (only if pods/exec is enabled)
  --dry-run <dir>          Render YAML manifests & Helm values into <dir> without applying
  --skip-wait              Do not block waiting for pods/Gateway readiness
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)       export PROFILE="$2"; shift 2 ;;
    --ns)            export NS="$2"; shift 2 ;;
    --user-tag)      export USER_TAG="$2"; shift 2 ;;
    --gateway-mode)  export GATEWAY_MODE="$2"; shift 2 ;;
    --kueue-queue)   export KUEUE_LOCAL_QUEUE="$2"; shift 2 ;;
    --with-curl-pod) WITH_CURL_POD=true; shift ;;
    --dry-run)       DRY_RUN_DIR="$2"; shift 2 ;;
    --skip-wait)     SKIP_WAIT=true; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"
validate_gpu_budget

OUT_DIR="${DRY_RUN_DIR:-$(mktemp -d)}"
mkdir -p "${OUT_DIR}"
if [[ -z "${DRY_RUN_DIR}" ]]; then
  trap 'rm -rf "${OUT_DIR}"' EXIT
fi

NODEPOOL_LINE="$(node_pool_selector_yaml)"
KUEUE_DEPLOY_LABELS="$(kueue_labels_yaml "${KUEUE_LOCAL_QUEUE}" "    ")"
PARENT_REF_YAML="$(gateway_parent_ref_yaml)"

render_model_manifests() {
  local pool_name="$1"
  local model_id="$2"
  local served_name="$3"
  local tp="$4"
  local min_rep="$5"
  local max_rep="$6"
  local max_len="$7"
  local cpu="$8"
  local mem="$9"
  local shm="${10}"
  local ephem_limit="${11}"
  local extra_args="${12}"
  local out_file="${13}"

  local extra_yaml
  extra_yaml="$(extra_args_to_yaml "${extra_args}")"

  cat > "${out_file}" <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${pool_name}
  namespace: ${NS}
  labels:
    app: ${pool_name}
    workshop: enterprise-a3-mega
    workshop-user: ${USER_TAG}
${KUEUE_DEPLOY_LABELS}
spec:
  replicas: ${min_rep}
  selector:
    matchLabels:
      app: ${pool_name}
  template:
    metadata:
      labels:
        app: ${pool_name}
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
              cpu: "${cpu}"
              memory: "${mem}"
              ephemeral-storage: "20Gi"
              nvidia.com/gpu: "${tp}"
            limits:
              cpu: "${cpu}"
              memory: "${mem}"
              ephemeral-storage: "${ephem_limit}"
              nvidia.com/gpu: "${tp}"
          args:
            - --model=${model_id}
            - --served-model-name=${served_name}
            - --tensor-parallel-size=${tp}
            - --max-model-len=${max_len}
            - --gpu-memory-utilization=0.85
${extra_yaml}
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
            sizeLimit: ${shm}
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
apiVersion: v1
kind: Service
metadata:
  name: ${pool_name}
  namespace: ${NS}
  labels:
    app: ${pool_name}
    workshop-user: ${USER_TAG}
spec:
  selector:
    app: ${pool_name}
  type: ClusterIP
  ports:
    - protocol: TCP
      port: 8000
      targetPort: 8000
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: ${pool_name}
  namespace: ${NS}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: ${pool_name}
  minReplicas: ${min_rep}
  maxReplicas: ${max_rep}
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
              metric.labels.name: ${pool_name}
        target:
          type: AverageValue
          averageValue: ${HPA_KV_CACHE_TARGET}
EOF
}

# 1. Render Pool A & Pool B Deployments + Services + HPAs
render_model_manifests \
  "${POOL_A_NAME}" "${MODEL_A}" "${SERVED_MODEL_A}" "${MODEL_A_TP}" \
  "${MODEL_A_MIN_REPLICAS}" "${MODEL_A_MAX_REPLICAS}" "${MODEL_A_MAX_LEN}" \
  "${MODEL_A_CPU}" "${MODEL_A_MEM}" "${MODEL_A_SHM}" "${MODEL_A_EPHEMERAL_STORAGE}" \
  "${MODEL_A_EXTRA_ARGS}" "${OUT_DIR}/01_model_a.yaml"

render_model_manifests \
  "${POOL_B_NAME}" "${MODEL_B}" "${SERVED_MODEL_B}" "${MODEL_B_TP}" \
  "${MODEL_B_MIN_REPLICAS}" "${MODEL_B_MAX_REPLICAS}" "${MODEL_B_MAX_LEN}" \
  "${MODEL_B_CPU}" "${MODEL_B_MEM}" "${MODEL_B_SHM}" "${MODEL_B_EPHEMERAL_STORAGE}" \
  "${MODEL_B_EXTRA_ARGS}" "${OUT_DIR}/02_model_b.yaml"

# 2. Render EPP Helm values (GKE Standard: autopilot=false, tuned for 80GB H100 Mega)
cat > "${OUT_DIR}/epp-values.yaml" <<EOF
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
          weight: 1
        - pluginRef: max-score-picker
EOF

# 3. Render InferenceObjectives (GAIE v1.3.1, unique per USER_TAG for shared-NS safety)
cat > "${OUT_DIR}/03_inference_objectives.yaml" <<EOF
---
apiVersion: inference.networking.x-k8s.io/v1alpha2
kind: InferenceObjective
metadata:
  name: ${OBJ_A_NAME}
  namespace: ${NS}
spec:
  priority: 10
  poolRef:
    group: inference.networking.k8s.io
    name: ${POOL_A_NAME}
---
apiVersion: inference.networking.x-k8s.io/v1alpha2
kind: InferenceObjective
metadata:
  name: ${OBJ_B_NAME}
  namespace: ${NS}
spec:
  priority: 10
  poolRef:
    group: inference.networking.k8s.io
    name: ${POOL_B_NAME}
EOF

# 4. Render Gateway (per-user mode only) + properly AND-ed HTTPRoutes
: > "${OUT_DIR}/04_gateway_and_routes.yaml"
if [[ "${GATEWAY_MODE}" == "per-user" ]]; then
  cat >> "${OUT_DIR}/04_gateway_and_routes.yaml" <<EOF
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: ${GATEWAY_NAME}
  namespace: ${NS}
spec:
  gatewayClassName: ${GATEWAY_CLASS}
  listeners:
    - protocol: HTTP
      port: ${GATEWAY_PORT}
      name: http
EOF
fi

cat >> "${OUT_DIR}/04_gateway_and_routes.yaml" <<EOF
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${ROUTE_A_NAME}
  namespace: ${NS}
spec:
  parentRefs:
${PARENT_REF_YAML}
  rules:
    - matches:
        - headers:
            - type: Exact
              name: X-Gateway-Model-Name
              value: ${SERVED_MODEL_A}
          path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: ${POOL_A_NAME}
          group: inference.networking.k8s.io
          kind: InferencePool
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: ${ROUTE_B_NAME}
  namespace: ${NS}
spec:
  parentRefs:
${PARENT_REF_YAML}
  rules:
    - matches:
        - headers:
            - type: Exact
              name: X-Gateway-Model-Name
              value: ${SERVED_MODEL_B}
          path:
            type: PathPrefix
            value: /
      backendRefs:
        - name: ${POOL_B_NAME}
          group: inference.networking.k8s.io
          kind: InferencePool
EOF

# 5. Optional in-cluster VPC curl-client (ONLY if --with-curl-pod; default uses Job smoke test with NO pods/exec!)
if [[ "${WITH_CURL_POD}" == "true" ]]; then
cat > "${OUT_DIR}/05_curl_client.yaml" <<EOF
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: curl-client-${USER_TAG}
  namespace: ${NS}
  labels:
    app: curl-client-${USER_TAG}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: curl-client-${USER_TAG}
  template:
    metadata:
      labels:
        app: curl-client-${USER_TAG}
    spec:
      containers:
        - name: curl
          image: ${CURL_IMAGE}
          command: ["sleep", "infinity"]
          resources:
            requests:
              cpu: "100m"
              memory: "128Mi"
            limits:
              cpu: "250m"
              memory: "256Mi"
EOF
fi

if [[ -n "${DRY_RUN_DIR}" ]]; then
  echo "Dry-run complete (${GATEWAY_MODE} gateway mode). Rendered manifests saved to: ${DRY_RUN_DIR}"
  ls -1 "${DRY_RUN_DIR}"
  exit 0
fi

# --- Live Cluster Deployment -------------------------------------------------
if ! kubectl get secret hf-secret -n "${NS}" >/dev/null 2>&1; then
  if [[ -z "${HF_TOKEN:-}" ]]; then
    echo "ERROR: Secret 'hf-secret' not found in namespace '${NS}' and HF_TOKEN is unset." >&2
    exit 1
  fi
  echo "Creating hf-secret in namespace ${NS}..."
  kubectl create secret generic hf-secret \
    -n "${NS}" \
    --from-literal="hf_api_token=${HF_TOKEN}" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

echo "[1/5] Deploying vLLM Pool A (${SERVED_MODEL_A}) & Pool B (${SERVED_MODEL_B})..."
kubectl apply -f "${OUT_DIR}/01_model_a.yaml"
kubectl apply -f "${OUT_DIR}/02_model_b.yaml"
if [[ "${WITH_CURL_POD}" == "true" ]]; then
  kubectl apply -f "${OUT_DIR}/05_curl_client.yaml"
fi

if [[ "${GATEWAY_MODE}" == "per-user" ]]; then
  echo "[2/5] Installing per-user Body-Based Routing (BBR ${GAIE_VERSION})..."
  helm upgrade --install "${BBR_RELEASE}" \
    --namespace "${NS}" \
    --version "${GAIE_VERSION}" \
    --set provider.name=gke \
    --set "inferenceGateway.name=${GATEWAY_NAME}" \
    oci://registry.k8s.io/gateway-api-inference-extension/charts/body-based-routing
else
  echo "[2/5] Using pre-provisioned shared Gateway (${GATEWAY_NS}/${GATEWAY_NAME}) & BBR (skipping BBR install)..."
fi

echo "[3/5] Installing InferencePools + EPP (${GAIE_VERSION})..."
helm upgrade --install "${POOL_A_NAME}" \
  --namespace "${NS}" \
  --dependency-update \
  --version "${GAIE_VERSION}" \
  --set "inferencePool.modelServers.matchLabels.app=${POOL_A_NAME}" \
  --set provider.name=gke \
  oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool \
  -f "${OUT_DIR}/epp-values.yaml"

helm upgrade --install "${POOL_B_NAME}" \
  --namespace "${NS}" \
  --dependency-update \
  --version "${GAIE_VERSION}" \
  --set "inferencePool.modelServers.matchLabels.app=${POOL_B_NAME}" \
  --set provider.name=gke \
  oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool \
  -f "${OUT_DIR}/epp-values.yaml"

echo "[4/5] Applying InferenceObjectives..."
kubectl apply -f "${OUT_DIR}/03_inference_objectives.yaml"

echo "[5/5] Applying HTTPRoutes (mode=${GATEWAY_MODE}, target=${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME})..."
kubectl apply -f "${OUT_DIR}/04_gateway_and_routes.yaml"

if [[ "${SKIP_WAIT}" == "false" ]]; then
  echo "Waiting for Kueue-admitted model deployments to become Ready..."
  kubectl rollout status "deployment/${POOL_A_NAME}" -n "${NS}" --timeout=900s
  kubectl rollout status "deployment/${POOL_B_NAME}" -n "${NS}" --timeout=900s
  kubectl wait "httproute/${ROUTE_A_NAME}" -n "${NS}" \
    --for=jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' --timeout=300s || true
  kubectl wait "httproute/${ROUTE_B_NAME}" -n "${NS}" \
    --for=jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status}=True' --timeout=300s || true
fi

GW_IP="$(kubectl get "gateway/${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || echo '<pending>')"
echo ""
echo "=================================================================="
echo " Lab 1 Deployed | NS=${NS} | USER=${USER_TAG} | PROFILE=${PROFILE} | GW=${GATEWAY_MODE}"
echo " Internal Gateway Endpoint:   http://${GW_IP}:${GATEWAY_PORT}"
echo " Kueue LocalQueue:            ${KUEUE_LOCAL_QUEUE:-<none>}"
echo "=================================================================="
echo "Run the job-based multi-model smoke test (NO kubectl exec required):"
echo "  ./scripts/smoke_test_job.sh --ns ${NS} --user-tag ${USER_TAG}"
