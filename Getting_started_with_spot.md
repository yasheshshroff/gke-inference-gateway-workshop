# Getting Started with Spot `a3-megagpu-8g` (Standalone / Self-Hosted Environment)

This runbook brings a **1-node Spot `a3-megagpu-8g` (8× NVIDIA H100 Mega 80GB)** workshop environment online on your own GKE Standard cluster in ~10 minutes, and cleanly tears it down afterward to stop GPU spend.

> **What stays preserved on your cluster between runs:**
> - Shared Internal Gateway `inference-gateway/vllm-ilb` (`gke-l7-rilb`) + Body-Based Router (`bbr-shared`, `v1.3.1`)
> - Kueue (`v0.21.0`) `ResourceFlavor`s (`a3-mega-h100`, `cpu-default`), `ClusterQueue`s (`workshop-a3-mega-cq`, `workshop-cpu-cq`), and `user-01` `LocalQueue`s (`workshop-gpu-lq`, `workshop-cpu-lq`)
> - Namespace `user-01` (`hf-secret`, `gpu-quota=8`, `gmp-system` RBAC, `PodMonitoring/vllm-metrics`)
> - Custom Cloud Monitoring dashboard **`GKE Inference Gateway Workshop (a3-mega)`**

---

## Step 1. Set Environment Variables, Authenticate & Connect `kubectl`

```bash
export PROJECT_ID="<YOUR_GCP_PROJECT_ID>"
export REGION="us-east5"                     # Or us-east4 / another zone with a3-megagpu-8g Spot capacity
export CLUSTER_LOCATION="us-east5-a"         # Zonal or regional cluster location
export CLUSTER_NAME="<YOUR_GKE_CLUSTER_NAME>"

gcloud auth login
gcloud config set project "${PROJECT_ID}"

gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --zone="${CLUSTER_LOCATION}" \
  --project="${PROJECT_ID}"
```

---

## Step 2. Create (or Recreate) the 1-Node Spot `a3-megagpu-8g` Node Pool

```bash
gcloud container node-pools create a3-mega-spot-pool \
  --cluster="${CLUSTER_NAME}" \
  --zone="${CLUSTER_LOCATION}" \
  --project="${PROJECT_ID}" \
  --machine-type=a3-megagpu-8g \
  --accelerator=type=nvidia-h100-mega-80gb,count=8,gpu-driver-version=default \
  --spot \
  --num-nodes=1 \
  --disk-type=pd-balanced \
  --disk-size=200 \
  --scopes=https://www.googleapis.com/auth/cloud-platform
```

Verify the Spot node is `Ready` with **8 allocatable H100 Mega GPUs** and local NVMe ephemeral storage (~5.6 TB):

```bash
kubectl get nodes -l cloud.google.com/gke-nodepool=a3-mega-spot-pool \
  -o custom-columns="NAME:.metadata.name,STATUS:.status.conditions[-1].type,SPOT:.metadata.labels.cloud\.google\.com/gke-spot,GPUS:.status.allocatable.nvidia\.com/gpu,EPH:.status.allocatable.ephemeral-storage"
```

*(If your chosen zone hits temporary Spot stockout, retry after a few minutes or try an alternate `a3-megagpu-8g` zone such as `us-east4-a`, `us-east4-b`, or `us-east5-a`.)*

---

## Step 3. Verify (or Bootstrap) Shared Backbone

If this is a **brand-new cluster**, run `./00_admin_cluster_prep.sh` once (see [`INFRA_PREFLIGHT_GUIDE.md`](./INFRA_PREFLIGHT_GUIDE.md)). If your cluster already ran `00_admin_cluster_prep.sh`, verify the backbone is healthy:

```bash
kubectl get gateway vllm-ilb -n inference-gateway
kubectl get pods -n inference-gateway
kubectl get clusterqueues,localqueues -A
kubectl get secret hf-secret -n user-01
kubectl get podmonitoring vllm-metrics -n user-01
```

Confirm:
- `gateway/vllm-ilb` shows `PROGRAMMED: True` and a private internal IP (e.g. `10.x.x.x`).
- `body-based-router` is `1/1 Running`.
- `hf-secret` and `podmonitoring/vllm-metrics` exist in `user-01`.

---

## Step 4. Load Workshop Environment & Deploy Lab 1

```bash
# Run from the root of this repository
unset MODEL_A MODEL_B SERVED_MODEL_A SERVED_MODEL_B
export GATEWAY_MODE="shared"                 # or "per-user" if deploying an isolated Gateway inside $NS
export GATEWAY_NS="inference-gateway"
export GATEWAY_NAME="vllm-ilb"
export KUEUE_LOCAL_QUEUE="workshop-gpu-lq"
export KUEUE_CPU_QUEUE="workshop-cpu-lq"
export NS="user-01"
export USER_TAG="user-01"
export PROFILE="fast"                        # fast | enterprise-prod
source ./config.env
```

### Option A — Deploy Full Lab 1 (Pool A + Pool B) in One Command

```bash
./scripts/deploy_lab1.sh --ns "${NS}" --user-tag "${USER_TAG}" --profile "${PROFILE}"
```

Wait ~60s after `Accepted=True` for the Regional Internal Load Balancer URL map to finish programming, then smoke-test:

```bash
./scripts/smoke_test_job.sh --ns "${NS}" --user-tag "${USER_TAG}"
```

### Option B — Live-Switch Pool A to `4 × TP=2` `google/gemma-4-31B-it` (`8/8` GPUs) for Lab 2 Exercise B2 vs. B3

If Pool B is not deployed (or scaled to `0`), you can dedicate all 8 H100 Mega GPUs to 4× `TP=2` replicas of `gemma-4-31B-it` for the sharpest `misconfigured` vs. `cache-optimized` prefix-cache contrast (`~9.6×` Median TTFT drop):

```bash
MODEL_B_MAX_REPLICAS=0 ./scripts/switch_model.sh \
  --ns "${NS}" \
  --slot a \
  --model google/gemma-4-31B-it \
  --tp 2 --min 4 --max 4 --max-len 32768 \
  --ephemeral-storage 100Gi \
  --extra-args "--dtype=bfloat16 --enable-prefix-caching --enable-chunked-prefill"
```

---

## Step 5. Run Lab 2 (Always Start with Step 0!)

Always run **Step 0** from [`lab2_monitoring_troubleshooting.md`](./lab2_monitoring_troubleshooting.md) before Exercise A or B so your shell `MODEL_A` / `SERVED_MODEL_A` / `GW_IP` auto-sync directly from live Kubernetes objects (preventing any `404` or `400` drift).

---

## Step 6. Tear Down After Use (Stop Spot GPU Spend)

```bash
# 1. Remove Lab 1 & Lab 2 workloads in user-01 (keeps shared Gateway, Kueue, hf-secret, and PodMonitoring intact)
./scripts/cleanup_lab1.sh --ns user-01 --user-tag user-01
kubectl delete job --all -n user-01 --ignore-not-found=true

# 2. Delete the Spot 8x H100 Mega node pool
gcloud container node-pools delete a3-mega-spot-pool \
  --cluster="${CLUSTER_NAME}" \
  --zone="${CLUSTER_LOCATION}" \
  --project="${PROJECT_ID}" \
  --quiet

# 3. Verify zero H100 Mega GPU nodes remain
kubectl get nodes -l cloud.google.com/gke-accelerator=nvidia-h100-mega-80gb
```
