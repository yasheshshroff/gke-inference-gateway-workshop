#!/usr/bin/env bash
# =============================================================================
# 00_admin_cluster_prep.sh — One-time instructor / cluster-admin preparation
# Target: GKE Standard cluster with 25 x a3-megagpu-8g (200 x H100 Mega 80GB)
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.env
source "${SCRIPT_DIR}/config.env"

echo "=================================================================="
echo " Enterprise a3-megagpu-8g Workshop — Cluster Admin Pre-Setup"
echo "=================================================================="
echo "  PROJECT_ID:       ${PROJECT_ID}"
echo "  REGION:           ${REGION}"
echo "  CLUSTER_LOCATION: ${CLUSTER_LOCATION}"
echo "  CLUSTER_NAME:     ${CLUSTER_NAME}"
echo "  NETWORK:          ${NETWORK}"
echo "  PROXY_SUBNET:     ${PROXY_SUBNET_NAME} (${PROXY_SUBNET_RANGE})"
echo "  GATEWAY_CLASS:    ${GATEWAY_CLASS}"
echo "  GAIE_VERSION:     ${GAIE_VERSION}"
echo "  NAMESPACES:       user-01 .. user-$(printf '%02d' "${NUM_USERS}") (${MAX_USER_GPUS} GPUs/user)"
echo "=================================================================="

if [[ "${PROJECT_ID}" == "CHANGE_ME_PROJECT" ]]; then
  echo "ERROR: Set PROJECT_ID before running this script." >&2
  exit 1
fi

# 1. Enable required Google Cloud APIs
echo "[1/8] Enabling required GCP APIs..."
gcloud services enable \
  container.googleapis.com \
  compute.googleapis.com \
  networkservices.googleapis.com \
  monitoring.googleapis.com \
  --project="${PROJECT_ID}"

# 2. Ensure Regional Proxy-Only Subnet exists (required for gke-l7-rilb)
echo "[2/8] Checking regional proxy-only subnet (${PROXY_SUBNET_NAME})..."
if gcloud compute networks subnets describe "${PROXY_SUBNET_NAME}" \
  --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  echo "  -> Proxy-only subnet already exists."
else
  # Also check if ANY REGIONAL_MANAGED_PROXY subnet already exists in this region/network
  EXISTING_PROXY="$(gcloud compute networks subnets list \
    --project="${PROJECT_ID}" \
    --filter="region:(${REGION}) AND network~/${NETWORK}$ AND purpose=REGIONAL_MANAGED_PROXY" \
    --format="value(name)" 2>/dev/null || true)"
  if [[ -n "${EXISTING_PROXY}" ]]; then
    echo "  -> Found existing proxy-only subnet in ${REGION}/${NETWORK}: ${EXISTING_PROXY} (skipping creation)."
  else
    echo "  -> Creating proxy-only subnet ${PROXY_SUBNET_NAME} (${PROXY_SUBNET_RANGE})..."
    gcloud compute networks subnets create "${PROXY_SUBNET_NAME}" \
      --project="${PROJECT_ID}" \
      --purpose=REGIONAL_MANAGED_PROXY \
      --role=ACTIVE \
      --region="${REGION}" \
      --network="${NETWORK}" \
      --range="${PROXY_SUBNET_RANGE}"
  fi
fi

# 3. Fetch cluster credentials & verify Gateway API + a3-megagpu-8g capacity
echo "[3/8] Connecting to GKE cluster (${CLUSTER_NAME})..."
gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --location="${CLUSTER_LOCATION}" \
  --project="${PROJECT_ID}"

GW_CHANNEL="$(gcloud container clusters describe "${CLUSTER_NAME}" \
  --location="${CLUSTER_LOCATION}" \
  --project="${PROJECT_ID}" \
  --format="value(networkConfig.gatewayApiConfig.channel)" 2>/dev/null || true)"
if [[ "${GW_CHANNEL}" != "CHANNEL_STANDARD" && "${GW_CHANNEL}" != "CHANNEL_EXPERIMENTAL" ]]; then
  echo "WARNING: Gateway API does not appear enabled (channel='${GW_CHANNEL}')."
  echo "         Enable it before the workshop with:"
  echo "         gcloud container clusters update ${CLUSTER_NAME} --location=${CLUSTER_LOCATION} --gateway-api=standard --project=${PROJECT_ID}"
fi

echo "  -> Detected ${GPU_ACCELERATOR} nodes:"
kubectl get nodes -l "cloud.google.com/gke-accelerator=${GPU_ACCELERATOR}" \
  -o custom-columns="NAME:.metadata.name,GPUS:.status.capacity.nvidia\.com/gpu,STATUS:.status.conditions[-1].type" || true

# 4. Install Gateway API Inference Extension (GAIE) v1.3.1 CRDs (GKE 1.34+ safe!)
echo "[4/8] Checking GAIE ${GAIE_VERSION} CRDs..."
if kubectl get crd inferencepools.inference.networking.k8s.io >/dev/null 2>&1; then
  echo "  -> GKE-managed v1 InferencePool CRD already exists; installing ONLY InferenceObjective CRD (preserving GKE-managed CRD)..."
  kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/raw/${GAIE_VERSION}/config/crd/bases/inference.networking.x-k8s.io_inferenceobjectives.yaml"
else
  echo "  -> InferencePool CRD not found (pre-1.34.0-gke.1626000 cluster); installing full GAIE ${GAIE_VERSION} manifests..."
  kubectl apply -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/manifests.yaml"
fi

# 5. Install Stackdriver Custom Metrics Adapter + IAM binding for HPA
echo "[5/8] Installing Custom Metrics Stackdriver Adapter..."
kubectl apply -f https://raw.githubusercontent.com/GoogleCloudPlatform/k8s-stackdriver/master/custom-metrics-stackdriver-adapter/deploy/production/adapter_new_resource_model.yaml

PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format="value(projectNumber)")"
gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --role="roles/monitoring.viewer" \
  --member="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${PROJECT_ID}.svc.id.goog/subject/ns/custom-metrics/sa/custom-metrics-stackdriver-adapter" \
  --condition=None >/dev/null

# 6. ClusterRole for GMP collector scraping /metrics (GKE Standard uses gmp-system!)
echo "[6/8] Creating ClusterRole for Inference Gateway metrics scraping (gmp-system)..."
kubectl apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: inference-gateway-metrics-reader
rules:
  - nonResourceURLs:
      - /metrics
    verbs:
      - get
EOF

# 7. Create isolated per-user namespaces with 8-GPU ResourceQuota & GMP RBAC
echo "[7/8] Provisioning ${NUM_USERS} attendee namespaces (${MAX_USER_GPUS} GPUs each)..."
for i in $(seq 1 "${NUM_USERS}"); do
  USER_NS="$(printf 'user-%02d' "${i}")"
  kubectl apply -f - <<EOF
---
apiVersion: v1
kind: Namespace
metadata:
  name: ${USER_NS}
  labels:
    workshop: enterprise-a3-mega
    workshop-user: ${USER_NS}
---
apiVersion: v1
kind: ResourceQuota
metadata:
  name: gpu-quota
  namespace: ${USER_NS}
spec:
  hard:
    requests.nvidia.com/gpu: "${MAX_USER_GPUS}"
    limits.nvidia.com/gpu: "${MAX_USER_GPUS}"
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: inference-gateway-sa-metrics-reader
  namespace: ${USER_NS}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata:
  name: inference-gateway-sa-metrics-reader-${USER_NS}
subjects:
  - kind: ServiceAccount
    name: inference-gateway-sa-metrics-reader
    namespace: ${USER_NS}
roleRef:
  kind: ClusterRole
  name: inference-gateway-metrics-reader
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: v1
kind: Secret
metadata:
  name: inference-gateway-sa-metrics-reader-secret
  namespace: ${USER_NS}
  annotations:
    kubernetes.io/service-account.name: inference-gateway-sa-metrics-reader
type: kubernetes.io/service-account-token
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: inference-gateway-sa-metrics-reader-secret-read
  namespace: ${USER_NS}
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["get", "list", "watch"]
    resourceNames: ["inference-gateway-sa-metrics-reader-secret"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: gmp-system-collector-secret-read
  namespace: ${USER_NS}
subjects:
  - kind: ServiceAccount
    name: collector
    namespace: gmp-system
roleRef:
  kind: Role
  name: inference-gateway-sa-metrics-reader-secret-read
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: monitoring.googleapis.com/v1
kind: PodMonitoring
metadata:
  name: vllm-metrics
  namespace: ${USER_NS}
spec:
  selector:
    matchLabels:
      workshop-user: ${USER_NS}
  endpoints:
    - port: http
      path: /metrics
      interval: 15s
EOF
done

# 8. Create custom Cloud Monitoring Dashboard for per-pod KV-cache A/B inspection
echo "[8/8] Creating custom Cloud Monitoring dashboard (if not present)..."
DASH_TITLE="GKE Inference Gateway Workshop (a3-mega)"
EXISTING_DASH="$(gcloud monitoring dashboards list \
  --project="${PROJECT_ID}" \
  --filter="displayName=\"${DASH_TITLE}\"" \
  --format="value(name)" 2>/dev/null || true)"

if [[ -n "${EXISTING_DASH}" ]]; then
  echo "  -> Dashboard '${DASH_TITLE}' already exists (${EXISTING_DASH})."
else
  gcloud monitoring dashboards create --project="${PROJECT_ID}" --config-from-file=- <<'EOF'
{
  "displayName": "GKE Inference Gateway Workshop (a3-mega)",
  "dashboardFilters": [
    {
      "filterType": "RESOURCE_LABEL",
      "labelKey": "namespace",
      "templateVariable": "namespace"
    }
  ],
  "mosaicLayout": {
    "columns": 48,
    "tiles": [
      {
        "xPos": 0,
        "yPos": 0,
        "width": 24,
        "height": 16,
        "widget": {
          "title": "Per-Pod vLLM KV Cache Utilization (vllm:kv_cache_usage_perc)",
          "xyChart": {
            "dataSets": [
              {
                "plotType": "LINE",
                "minAlignmentPeriod": "60s",
                "timeSeriesQuery": {
                  "timeSeriesFilter": {
                    "filter": "metric.type=\"prometheus.googleapis.com/vllm:kv_cache_usage_perc/gauge\" resource.type=\"prometheus_target\"",
                    "aggregation": {
                      "alignmentPeriod": "60s",
                      "perSeriesAligner": "ALIGN_MEAN",
                      "crossSeriesReducer": "REDUCE_MEAN",
                      "groupByFields": ["resource.label.\"namespace\"", "metric.label.\"pod\""]
                    }
                  }
                }
              }
            ],
            "yAxis": { "label": "Fraction (0-1)", "scale": "LINEAR" }
          }
        }
      },
      {
        "xPos": 24,
        "yPos": 0,
        "width": 24,
        "height": 16,
        "widget": {
          "title": "InferencePool Average KV Cache (HPA Metric)",
          "xyChart": {
            "dataSets": [
              {
                "plotType": "LINE",
                "minAlignmentPeriod": "60s",
                "timeSeriesQuery": {
                  "timeSeriesFilter": {
                    "filter": "metric.type=\"prometheus.googleapis.com/inference_pool_average_kv_cache_utilization/gauge\" resource.type=\"prometheus_target\"",
                    "aggregation": {
                      "alignmentPeriod": "60s",
                      "perSeriesAligner": "ALIGN_MEAN",
                      "crossSeriesReducer": "REDUCE_MEAN",
                      "groupByFields": ["metric.label.\"name\""]
                    }
                  }
                }
              }
            ],
            "yAxis": { "label": "Utilization", "scale": "LINEAR" }
          }
        }
      },
      {
        "xPos": 0,
        "yPos": 16,
        "width": 24,
        "height": 16,
        "widget": {
          "title": "Per-Pod Requests Waiting (vllm:num_requests_waiting)",
          "xyChart": {
            "dataSets": [
              {
                "plotType": "LINE",
                "minAlignmentPeriod": "60s",
                "timeSeriesQuery": {
                  "timeSeriesFilter": {
                    "filter": "metric.type=\"prometheus.googleapis.com/vllm:num_requests_waiting/gauge\" resource.type=\"prometheus_target\"",
                    "aggregation": {
                      "alignmentPeriod": "60s",
                      "perSeriesAligner": "ALIGN_MEAN",
                      "crossSeriesReducer": "REDUCE_MEAN",
                      "groupByFields": ["resource.label.\"namespace\"", "metric.label.\"pod\""]
                    }
                  }
                }
              }
            ],
            "yAxis": { "label": "Requests", "scale": "LINEAR" }
          }
        }
      },
      {
        "xPos": 24,
        "yPos": 16,
        "width": 24,
        "height": 16,
        "widget": {
          "title": "Per-Pod Queue Time (vllm:request_queue_time_seconds)",
          "xyChart": {
            "dataSets": [
              {
                "plotType": "LINE",
                "minAlignmentPeriod": "60s",
                "timeSeriesQuery": {
                  "timeSeriesFilter": {
                    "filter": "metric.type=\"prometheus.googleapis.com/vllm:request_queue_time_seconds/histogram\" resource.type=\"prometheus_target\"",
                    "aggregation": {
                      "alignmentPeriod": "60s",
                      "perSeriesAligner": "ALIGN_DELTA",
                      "crossSeriesReducer": "REDUCE_PERCENTILE_95",
                      "groupByFields": ["resource.label.\"namespace\"", "metric.label.\"pod\""]
                    }
                  }
                }
              }
            ],
            "yAxis": { "label": "Seconds (P95)", "scale": "LINEAR" }
          }
        }
      }
    ]
  }
}
EOF
fi

echo ""
echo "Admin pre-setup complete! Check namespaces with:"
echo "  kubectl get ns -l workshop=enterprise-a3-mega"
