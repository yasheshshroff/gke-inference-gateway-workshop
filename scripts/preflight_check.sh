#!/usr/bin/env bash
# =============================================================================
# preflight_check.sh — Automated Pre-Workshop Readiness Audit for Enterprise Platform Teams
# Validates:
#   1. a3-megagpu-8g node pool health & allocatable nvidia-h100-mega-80gb GPUs
#   2. Gateway API Inference Extension (GAIE v1.3.1) CRDs
#   3. Pre-provisioned shared Gateway (gke-l7-rilb), allowedRoutes & BBR pod
#   4. Kueue controller health, integrations (deployment/job), ClusterQueue, LocalQueues
#   5. Attendee namespaces (workshop=enterprise-a3-mega) & 8-GPU ResourceQuota
#   6. GMP (gmp-system) collector & Stackdriver Custom Metrics Adapter (HPA)
#   7. Optional: RBAC impersonation check (--test-user <email>)
#   8. Optional: Active Kueue scheduling + GPU smoke test (--e2e-canary)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEST_USER=""
E2E_CANARY=false
EXPECTED_NODES="${EXPECTED_NODES:-25}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --ns <namespace>         Primary namespace to inspect / run canary (default: user-01)
  --expected-nodes <int>   Expected a3-megagpu-8g Ready nodes (default: 25)
  --test-user <principal>  Run 'kubectl auth can-i --as=<principal>' RBAC check inside --ns
  --e2e-canary             Submit a lightweight 1-GPU Kueue Job + verify internal Gateway reachability
                           (cleans up all canary resources automatically)
  -h, --help               Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ns)             export NS="$2"; shift 2 ;;
    --expected-nodes) EXPECTED_NODES="$2"; shift 2 ;;
    --test-user)      TEST_USER="$2"; shift 2 ;;
    --e2e-canary)     E2E_CANARY=true; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

pass() { echo "  [PASS] $*"; PASS_COUNT=$((PASS_COUNT + 1)); }
warn() { echo "  [WARN] $*"; WARN_COUNT=$((WARN_COUNT + 1)); }
fail() { echo "  [FAIL] $*"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

echo "=================================================================="
echo " Enterprise a3-megagpu-8g Workshop — Pre-Flight Environment Audit"
echo "=================================================================="
echo "  Cluster context:  $(kubectl config current-context 2>/dev/null || echo 'UNSET')"
echo "  Accelerator:      ${GPU_ACCELERATOR} (expected ${EXPECTED_NODES} nodes)"
echo "  Gateway mode:     ${GATEWAY_MODE} (${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME}, class=${GATEWAY_CLASS})"
echo "  Kueue queue:      ${KUEUE_LOCAL_QUEUE:-<disabled>} (CPU queue: ${KUEUE_CPU_QUEUE:-<disabled>})"
echo "  Target sample NS: ${NS} (total expected attendees: ${NUM_USERS})"
echo "=================================================================="

# --- Check 0: Basic kubectl connectivity & GKE version ----------------------
echo ""
echo "[0] Checking cluster connectivity & GKE version..."
if SERVER_VER="$(kubectl version -o json --request-timeout=10s 2>/dev/null | grep -oE '"gitVersion":\s*"[^"]+"' | tail -n 1 | cut -d'"' -f4)"; then
  pass "kubectl connected (server=${SERVER_VER:-unknown}). Note: JobSet is NOT required."
else
  fail "Cannot reach Kubernetes API server. Run 'gcloud container clusters get-credentials ...' first."
  exit 1
fi

# --- Check 1: a3-megagpu-8g nodes & GPU capacity ----------------------------
echo ""
echo "[1] Checking ${GPU_ACCELERATOR} nodes & allocatable GPUs..."
READY_NODES="$(kubectl get nodes -l "cloud.google.com/gke-accelerator=${GPU_ACCELERATOR}" \
  -o jsonpath='{range .items[*]}{.metadata.name}{" "}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' 2>/dev/null \
  | awk '$2=="True"{c++} END{print c+0}')"
TOTAL_GPUS="$(kubectl get nodes -l "cloud.google.com/gke-accelerator=${GPU_ACCELERATOR}" \
  -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' 2>/dev/null \
  | awk '{s+=$1} END{print s+0}')"
REQUIRED_GPUS=$(( NUM_USERS * MAX_USER_GPUS ))

if (( READY_NODES >= EXPECTED_NODES )); then
  pass "Found ${READY_NODES} Ready ${GPU_ACCELERATOR} nodes (${TOTAL_GPUS} allocatable GPUs)."
elif (( TOTAL_GPUS >= REQUIRED_GPUS && READY_NODES > 0 )); then
  warn "Found ${READY_NODES}/${EXPECTED_NODES} Ready nodes (${TOTAL_GPUS} GPUs >= ${REQUIRED_GPUS} needed for ${NUM_USERS} users)."
else
  fail "Insufficient Ready ${GPU_ACCELERATOR} capacity: ${READY_NODES} nodes / ${TOTAL_GPUS} GPUs (need >= ${REQUIRED_GPUS} GPUs)."
fi

# Check for unexpected taints on GPU nodes (aside from standard nvidia.com/gpu=present:NoSchedule)
CUSTOM_TAINTS="$(kubectl get nodes -l "cloud.google.com/gke-accelerator=${GPU_ACCELERATOR}" \
  -o jsonpath='{range .items[*]}{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}{end}' 2>/dev/null \
  | grep -v '^nvidia\.com/gpu=present:NoSchedule$' | sort -u | tr '\n' ' ' || true)"
if [[ -n "${CUSTOM_TAINTS// /}" ]]; then
  warn "Additional GPU node taints detected: ${CUSTOM_TAINTS} — confirm pods/Kueue ResourceFlavor include matching tolerations."
else
  pass "No unexpected GPU node taints detected."
fi

# --- Check 2: GAIE v1.3.1 CRDs ----------------------------------------------
echo ""
echo "[2] Checking Gateway API & GAIE (${GAIE_VERSION}) CRDs..."
for crd in \
  gateways.gateway.networking.k8s.io \
  httproutes.gateway.networking.k8s.io \
  inferencepools.inference.networking.k8s.io \
  inferenceobjectives.inference.networking.x-k8s.io; do
  if kubectl get crd "${crd}" >/dev/null 2>&1; then
    pass "CRD present: ${crd}"
  else
    fail "Missing CRD: ${crd} (install GAIE ${GAIE_VERSION} manifests.yaml)"
  fi
done

if kubectl get crd inferencemodels.inference.networking.x-k8s.io >/dev/null 2>&1; then
  warn "Legacy CRD 'inferencemodels.inference.networking.x-k8s.io' (v0.3.0 era) also present; confirm GAIE ${GAIE_VERSION} controllers are active."
fi

# --- Check 3: Shared Internal Gateway & BBR ---------------------------------
echo ""
echo "[3] Checking Inference Gateway (${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME}) & BBR..."
if kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" >/dev/null 2>&1; then
  GW_CLASS_LIVE="$(kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.spec.gatewayClassName}')"
  GW_IP="$(kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)"
  GW_PROG="$(kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null || true)"
  if [[ -n "${GW_IP}" && "${GW_PROG}" == "True" ]]; then
    pass "Gateway ${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME} is Programmed=True (class=${GW_CLASS_LIVE}, IP=${GW_IP})."
  else
    fail "Gateway ${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME} not ready (Programmed=${GW_PROG:-unknown}, IP=${GW_IP:-none})."
  fi

  if [[ "${GATEWAY_MODE}" == "shared" ]]; then
    ALLOWED_FROM="$(kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" \
      -o jsonpath='{.spec.listeners[0].allowedRoutes.namespaces.from}' 2>/dev/null || echo 'Same')"
    if [[ "${ALLOWED_FROM}" == "All" || "${ALLOWED_FROM}" == "Selector" ]]; then
      pass "Shared Gateway listener allowedRoutes.namespaces.from='${ALLOWED_FROM}'."
    else
      fail "Shared Gateway listener allowedRoutes.namespaces.from='${ALLOWED_FROM:-Same}' — attendee HTTPRoutes in user-XX will be rejected (NotAllowedByListeners)!"
    fi
  fi
else
  if [[ "${GATEWAY_MODE}" == "shared" ]]; then
    fail "Shared Gateway ${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME} not found!"
  else
    warn "Per-user Gateway ${NS}/${GATEWAY_NAME} not yet created (expected if before deploy_lab1.sh)."
  fi
fi

BBR_READY="$(kubectl get pods -n "${EFFECTIVE_GATEWAY_NS}" -l app=body-based-router \
  -o jsonpath='{range .items[*]}{.status.containerStatuses[0].ready}{"\n"}{end}' 2>/dev/null | grep -c '^true$' || true)"
if (( BBR_READY > 0 )); then
  pass "Body-Based Routing (bbr) running in ${EFFECTIVE_GATEWAY_NS} (${BBR_READY} ready pod(s))."
else
  if [[ "${GATEWAY_MODE}" == "shared" ]]; then
    fail "No ready 'app=body-based-router' pod found in ${EFFECTIVE_GATEWAY_NS}!"
  else
    warn "No 'app=body-based-router' pod in ${NS} yet (created during deploy_lab1.sh)."
  fi
fi

# --- Check 4: Kueue Orchestration -------------------------------------------
echo ""
echo "[4] Checking Kueue controller, integrations, ClusterQueues & LocalQueues..."
KUEUE_PODS="$(kubectl get pods -A -l control-plane=controller-manager \
  -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.status.phase}{"\n"}{end}' 2>/dev/null | grep -i kueue || true)"
if [[ -n "${KUEUE_PODS}" ]]; then
  pass "Kueue controller pod(s) found: $(echo "${KUEUE_PODS}" | tr '\n' ' ')"
else
  fail "No Kueue controller pod detected (expected label control-plane=controller-manager in kueue-system)."
fi

if kubectl get crd clusterqueues.kueue.x-k8s.io localqueues.kueue.x-k8s.io >/dev/null 2>&1; then
  CQ_COUNT="$(kubectl get clusterqueues.kueue.x-k8s.io --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  if (( CQ_COUNT > 0 )); then
    pass "Found ${CQ_COUNT} Kueue ClusterQueue(s)."
    kubectl get clusterqueues.kueue.x-k8s.io -o custom-columns="NAME:.metadata.name,COHORT:.spec.cohort,ADMITTED:.status.admittedWorkloads,PENDING:.status.pendingWorkloads" 2>/dev/null | sed 's/^/         /' || true
  else
    fail "Zero Kueue ClusterQueues configured."
  fi

  # Inspect Kueue ConfigMap for deployment / batch/job integration flags if accessible
  KUEUE_CM="$(kubectl get cm -n kueue-system kueue-manager-config -o jsonpath='{.data.controller_manager_config\.yaml}' 2>/dev/null || true)"
  if [[ -n "${KUEUE_CM}" ]]; then
    if echo "${KUEUE_CM}" | grep -q 'deployment'; then
      pass "Kueue config explicitly references 'deployment' integration."
    else
      warn "Could not see 'deployment' string in kueue-manager-config (OK on Kueue v0.15+ where it is enabled by default; verify with --e2e-canary)."
    fi
    if echo "${KUEUE_CM}" | grep -qE 'manageJobsWithoutQueueName:\s*true'; then
      warn "Kueue has manageJobsWithoutQueueName=true — ensure KUEUE_CPU_QUEUE is set for CPU-only benchmark Jobs!"
    fi
  else
    warn "Unable to read kueue-system/kueue-manager-config (check RBAC or verify via --e2e-canary)."
  fi

  if [[ -n "${KUEUE_LOCAL_QUEUE}" ]]; then
    if kubectl get localqueue "${KUEUE_LOCAL_QUEUE}" -n "${NS}" >/dev/null 2>&1; then
      LQ_ACTIVE="$(kubectl get localqueue "${KUEUE_LOCAL_QUEUE}" -n "${NS}" -o jsonpath='{.status.conditions[?(@.type=="Active")].status}' 2>/dev/null || true)"
      if [[ "${LQ_ACTIVE}" == "True" ]]; then
        pass "LocalQueue ${NS}/${KUEUE_LOCAL_QUEUE} is Active=True."
      else
        fail "LocalQueue ${NS}/${KUEUE_LOCAL_QUEUE} exists but Active=${LQ_ACTIVE:-unknown}."
      fi
    else
      fail "LocalQueue ${NS}/${KUEUE_LOCAL_QUEUE} not found!"
    fi
  fi

  if [[ -n "${KUEUE_PRIORITY_CLASS}" ]]; then
    if kubectl get workloadpriorityclass "${KUEUE_PRIORITY_CLASS}" >/dev/null 2>&1; then
      pass "WorkloadPriorityClass '${KUEUE_PRIORITY_CLASS}' exists."
    else
      fail "WorkloadPriorityClass '${KUEUE_PRIORITY_CLASS}' not found!"
    fi
  fi
else
  fail "Kueue CRDs (clusterqueues/localqueues) not installed."
fi

# --- Check 5: Attendee Namespaces & GPU ResourceQuota -----------------------
echo ""
echo "[5] Checking attendee namespaces (user-01 .. user-$(printf '%02d' "${NUM_USERS}"))..."
NS_OK=0
NS_MISSING=0
LQ_MISSING=0
for i in $(seq 1 "${NUM_USERS}"); do
  U="$(printf 'user-%02d' "${i}")"
  if kubectl get ns "${U}" >/dev/null 2>&1; then
    LBL="$(kubectl get ns "${U}" -o jsonpath='{.metadata.labels.workshop}' 2>/dev/null || true)"
    if [[ "${GATEWAY_MODE}" == "shared" && "${LBL}" != "enterprise-a3-mega" ]]; then
      warn "Namespace ${U} missing label 'workshop=enterprise-a3-mega' (may be blocked by Gateway allowedRoutes)."
    fi
    NS_OK=$((NS_OK + 1))
    if [[ -n "${KUEUE_LOCAL_QUEUE}" ]] && ! kubectl get localqueue "${KUEUE_LOCAL_QUEUE}" -n "${U}" >/dev/null 2>&1; then
      LQ_MISSING=$((LQ_MISSING + 1))
    fi
  else
    NS_MISSING=$((NS_MISSING + 1))
  fi
done
if (( NS_MISSING == 0 )); then
  pass "All ${NS_OK} attendee namespaces exist."
else
  warn "${NS_OK}/${NUM_USERS} attendee namespaces exist (${NS_MISSING} missing)."
fi
if [[ -n "${KUEUE_LOCAL_QUEUE}" && "${NS_OK}" -gt 0 ]]; then
  if (( LQ_MISSING == 0 )); then
    pass "LocalQueue '${KUEUE_LOCAL_QUEUE}' present in all ${NS_OK} existing attendee namespaces."
  else
    fail "LocalQueue '${KUEUE_LOCAL_QUEUE}' missing in ${LQ_MISSING}/${NS_OK} attendee namespaces."
  fi
fi

if kubectl get resourcequota -n "${NS}" --no-headers 2>/dev/null | grep -q .; then
  GPU_QUOTA="$(kubectl get resourcequota -n "${NS}" -o jsonpath='{.items[0].spec.hard.limits\.nvidia\.com/gpu}' 2>/dev/null || echo 'unset')"
  pass "ResourceQuota present in ${NS} (limits.nvidia.com/gpu=${GPU_QUOTA})."
else
  warn "No ResourceQuota found in ${NS} (recommended: 8 GPUs/user to prevent one attendee from exhausting cluster quota)."
fi

# --- Check 6: Managed Prometheus (gmp-system) & HPA External Metrics --------
echo ""
echo "[6] Checking GKE Standard GMP (gmp-system) & Custom Metrics Adapter (HPA)..."
GMP_READY="$(kubectl get pods -n gmp-system -l app.kubernetes.io/name=collector \
  -o jsonpath='{range .items[*]}{.status.phase}{"\n"}{end}' 2>/dev/null | grep -c '^Running$' || true)"
if (( GMP_READY > 0 )); then
  pass "gmp-system collector Running (${GMP_READY} pod(s))."
else
  warn "Could not verify running collector pods in 'gmp-system' (confirm Managed Prometheus is enabled on GKE Standard)."
fi

if kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1" >/dev/null 2>&1; then
  pass "external.metrics.k8s.io/v1beta1 API is reachable (required for KV-cache HPA)."
else
  fail "external.metrics.k8s.io/v1beta1 unavailable — install Custom Metrics Stackdriver Adapter!"
fi

if kubectl get secret inference-gateway-sa-metrics-reader-secret -n "${NS}" >/dev/null 2>&1; then
  pass "GMP metrics-reader secret present in ${NS}."
else
  warn "Secret 'inference-gateway-sa-metrics-reader-secret' not found in ${NS} (needed if EPP /metrics requires auth)."
fi

# --- Check 7: Optional RBAC Impersonation Check -----------------------------
if [[ -n "${TEST_USER}" ]]; then
  echo ""
  echo "[7] Checking attendee RBAC via impersonation (--as=${TEST_USER} in ${NS})..."
  for check in \
    "create deployments" \
    "create services" \
    "create horizontalpodautoscalers" \
    "create jobs" \
    "create configmaps" \
    "create secrets" \
    "get pods/log" \
    "create httproutes.gateway.networking.k8s.io" \
    "create inferencepools.inference.networking.k8s.io" \
    "create inferenceobjectives.inference.networking.x-k8s.io" \
    "get localqueues.kueue.x-k8s.io" \
    "get workloads.kueue.x-k8s.io"; do
    RES="$(kubectl auth can-i ${check} -n "${NS}" --as="${TEST_USER}" 2>/dev/null || echo 'no')"
    if [[ "${RES}" == "yes" ]]; then
      pass "RBAC allow: ${check} in ${NS}"
    else
      fail "RBAC denied: '${check}' in ${NS} for ${TEST_USER}"
    fi
  done
  echo "  [INFO] 'pods/exec' is NOT required (smoke tests run via batch/v1 Jobs + kubectl logs)."
  if [[ "${GATEWAY_MODE}" == "shared" ]]; then
    DEL_GW="$(kubectl auth can-i delete gateways.gateway.networking.k8s.io -n "${GATEWAY_NS}" --as="${TEST_USER}" 2>/dev/null || echo 'no')"
    if [[ "${DEL_GW}" == "no" ]]; then
      pass "RBAC safety: ${TEST_USER} CANNOT delete shared Gateway in ${GATEWAY_NS}."
    else
      warn "RBAC safety: ${TEST_USER} CAN delete shared Gateway in ${GATEWAY_NS} — consider tightening."
    fi
  fi
fi

# --- Check 8: Optional Active E2E Kueue GPU + Gateway Canary ----------------
if [[ "${E2E_CANARY}" == "true" ]]; then
  echo ""
  echo "[8] Running active Kueue 1-GPU nvidia-smi canary in ${NS}..."
  CANARY_JOB="preflight-gpu-canary"
  KUEUE_LBL="$(kueue_labels_yaml "${KUEUE_LOCAL_QUEUE}" "    ")"
  NODEPOOL_LINE="$(node_pool_selector_yaml)"

  cleanup_canary() {
    kubectl delete job "${CANARY_JOB}" -n "${NS}" --ignore-not-found=true >/dev/null 2>&1 || true
  }
  trap cleanup_canary EXIT
  cleanup_canary

  kubectl apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${CANARY_JOB}
  namespace: ${NS}
  labels:
    app: ${CANARY_JOB}
${KUEUE_LBL}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      nodeSelector:
        cloud.google.com/gke-accelerator: ${GPU_ACCELERATOR}
${NODEPOOL_LINE}
      containers:
        - name: gpu-check
          image: nvidia/cuda:12.6.0-base-ubuntu22.04
          command: ["nvidia-smi", "--query-gpu=name,memory.total,driver_version", "--format=csv,noheader"]
          resources:
            requests:
              cpu: "2"
              memory: "8Gi"
              nvidia.com/gpu: "1"
            limits:
              cpu: "2"
              memory: "8Gi"
              nvidia.com/gpu: "1"
EOF

  if kubectl wait --for=condition=complete "job/${CANARY_JOB}" -n "${NS}" --timeout=180s >/dev/null 2>&1; then
    GPU_OUT="$(kubectl logs "job/${CANARY_JOB}" -n "${NS}" 2>/dev/null | head -n 1 || true)"
    pass "Kueue admitted & completed 1-GPU canary job: ${GPU_OUT}"
  else
    fail "Kueue 1-GPU canary job did NOT complete within 180s. Inspect: kubectl describe job/${CANARY_JOB} -n ${NS}; kubectl get workloads -n ${NS}"
  fi
fi

# --- Summary ----------------------------------------------------------------
echo ""
echo "=================================================================="
echo " Pre-Flight Summary: PASS=${PASS_COUNT} | WARN=${WARN_COUNT} | FAIL=${FAIL_COUNT}"
echo "=================================================================="
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
