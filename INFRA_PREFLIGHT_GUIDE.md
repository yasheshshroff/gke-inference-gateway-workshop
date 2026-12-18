# Enterprise Platform / Infra AI Team — Pre-Workshop Readiness & Validation Guide

**Audience:** Enterprise Platform / Infrastructure & MLOps Teams preparing a shared multi-tenant GKE cluster for hands-on workshops (or operators validating a standalone cluster).  
**Target Environment:** **GKE Standard (1.34+)** cluster with **`a3-megagpu-8g`** (**8× `nvidia-h100-mega-80gb`** GPUs/node; Spot or Reserved), orchestrated by **Kueue**, with a pre-provisioned **Internal GKE Inference Gateway (`gke-l7-rilb`, GAIE `v1.3.1`)**.

> **Explicitly NOT Required:**
> * **No `JobSet` CRDs** (all labs use standard `Deployment` + `batch/v1` `Job` only).
> * **No `kubectl exec` (`pods/exec`) RBAC** (smoke tests run via short-lived `batch/v1` `Job`s + `kubectl logs`).
> * **No external Load Balancer IP** (all traffic stays private inside your VPC via `gke-l7-rilb`).

---

## 1. Quick Start — Run the Automated Pre-Flight Check (`< 60s`)

```bash
export PROJECT_ID="<enterprise-project-id>"
export REGION="us-east4"
export CLUSTER_LOCATION="<region-or-zone>"
export CLUSTER_NAME="<gke-cluster-name>"
export GATEWAY_MODE="shared"                       # shared (pre-provisioned) | per-user
export GATEWAY_NS="<gateway-namespace>"            # e.g. inference-gateway
export GATEWAY_NAME="<gateway-name>"               # e.g. vllm-ilb
export KUEUE_LOCAL_QUEUE="<gpu-local-queue>"       # e.g. workshop-gpu-lq
export KUEUE_CPU_QUEUE="<cpu-local-queue>"         # e.g. workshop-cpu-lq (for CPU-only Jobs)
export NUM_USERS=16                                # 10-15 expected + walk-ins

# 1) Read-only audit of GKE 1.34+, extra GAIE v1.3.1 CRDs, shared Gateway, BBR, Kueue & GMP/HPA:
./scripts/preflight_check.sh --ns user-01

# 2) Optional: Impersonate a sample attendee to verify RBAC (no pods/exec required):
./scripts/preflight_check.sh --test-user "attendee@enterprise.example.com" --ns user-01

# 3) Optional: Active 1-GPU Kueue scheduling canary (~2 min, auto-cleans up):
./scripts/preflight_check.sh --e2e-canary --ns user-01
```

---

## 2. Minimal Sample Recipe to Validate Before the Dry Run

Once `preflight_check.sh` passes, run this 5-minute end-to-end check on your cluster (deploys **Model A** + **Model B** via Kueue, attaches `HTTPRoute`s to the shared `gke-l7-rilb` Gateway, smoke-tests via a `batch/v1` `Job`, and cleans up cleanly):

```bash
export HF_TOKEN="<hf-read-token-with-gemma4-access>"

# Recipe 1: Deploy 2-model InferencePool stack (or pass --profile minimal-2gpu to use only 2 GPUs)
./scripts/deploy_lab1.sh --ns user-01 --profile fast

# Run job-based multi-model smoke test (no kubectl exec needed!)
./scripts/smoke_test_job.sh --ns user-01

# Recipe 2 (optional): Verify live model switch to Gemma 4 31B TP=2 on NVLink
./scripts/switch_model.sh --ns user-01 --slot a --model google/gemma-4-31B-it --tp 2 --min 1 --max 2

# Tear down (leaves shared Gateway & BBR completely untouched)
./scripts/cleanup_lab1.sh --ns user-01
```

---

## 3. Exact Infrastructure Requirements (Shared Gateway + Kueue)

### A. Namespace Topology (Both Options Supported!)
* **Option 1 — Dedicated Namespace per Attendee *(Recommended)*:** `user-01` .. `user-16`, each labeled `workshop=enterprise-a3-mega` with an **8-GPU `ResourceQuota`** and a `LocalQueue` named `${KUEUE_LOCAL_QUEUE}`.
* **Option 2 — Single Shared Training Namespace:** One namespace (e.g., `NS=workshop-training`, labeled `workshop=enterprise-a3-mega`) where each attendee sets a unique **`USER_TAG`** (e.g., `export USER_TAG=u01`). All Deployments, Services, HPAs, InferencePools, Objectives, HTTPRoutes, Jobs, and `--served-model-name` values automatically embed `${USER_TAG}` so resources never collide!

### B. Required Project APIs
```bash
gcloud services enable \
  container.googleapis.com \
  compute.googleapis.com \
  networkservices.googleapis.com \
  monitoring.googleapis.com \
  --project="${PROJECT_ID}"
```

### C. Shared Internal GKE Inference Gateway (`gke-l7-rilb`) & GKE 1.34+ CRDs
**GKE 1.34+ ships with Inference Gateway enabled, but some GAIE `v1.3.1` CRDs still need explicit installation.** Confirm:

1. **All 4 CRDs installed (`v1.3.1`, GKE 1.34+ safe):** GKE `1.34.0-gke.1626000+` automatically manages the GA `v1` `InferencePool` CRD (`inferencepools.inference.networking.k8s.io`) — do **not** overwrite it with full `manifests.yaml`. Install **only `InferenceObjective`**:
   ```bash
   kubectl get crd \
     gateways.gateway.networking.k8s.io \
     httproutes.gateway.networking.k8s.io \
     inferencepools.inference.networking.k8s.io \
     inferenceobjectives.inference.networking.x-k8s.io
   # GKE 1.34.0-gke.1626000+ (install ONLY InferenceObjective; preserve GKE-managed InferencePool CRD):
   kubectl apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/raw/v1.3.1/config/crd/bases/inference.networking.x-k8s.io_inferenceobjectives.yaml
   # Only on clusters < 1.34.0-gke.1626000 where inferencepools.inference.networking.k8s.io is missing:
   # kubectl apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.3.1/manifests.yaml
   ```
2. **Regional Proxy-Only Subnet** in `us-east4` (`purpose=REGIONAL_MANAGED_PROXY`, `role=ACTIVE`, `/23` recommended).
3. **Cross-Namespace `allowedRoutes` on the shared `Gateway` listener** *(CRITICAL — without this, attendee `HTTPRoute`s fail with `NotAllowedByListeners`!)*:
   ```yaml
   apiVersion: gateway.networking.k8s.io/v1
   kind: Gateway
   metadata:
     name: vllm-ilb
     namespace: inference-gateway
   spec:
     gatewayClassName: gke-l7-rilb
     listeners:
       - name: http
         protocol: HTTP
         port: 80
         allowedRoutes:
           namespaces:
             from: Selector
             selector:
               matchLabels:
                 workshop: enterprise-a3-mega
   ```
4. **Body-Based Routing (`bbr` `v1.3.1`) installed ONCE** attached to the shared `Gateway`:
   ```bash
   helm upgrade --install bbr-shared \
     --namespace inference-gateway \
     --version v1.3.1 \
     --set provider.name=gke \
     --set inferenceGateway.name=vllm-ilb \
     oci://registry.k8s.io/gateway-api-inference-extension/charts/body-based-routing
   ```
   > **Zero model-name collisions & BBR 250 KB limit:** Each attendee's `vLLM` server starts with `--served-model-name=${USER_TAG}/${MODEL_ID}` (e.g., `user-01/google/gemma-4-E2B-it`) and their `HTTPRoute` matches `X-Gateway-Model-Name: user-01/google/gemma-4-E2B-it`. Note that BBR enforces a **250 KB request-body streaming cap** (payloads `>250 KB` bypass body inspection).

### D. Optional Capacity Reservation (Taint / Cordon Before Workshop)
To reserve dedicated `a3-megagpu-8g` nodes (e.g., 1 node = 8 GPUs per attendee, or Spot nodes for cost-optimized labs), either:
* Set `nominalQuota` on a dedicated Kueue `ClusterQueue` (`workshop-a3-mega-cq`, e.g., `8 × attendees`), **or**
* Apply a node taint (e.g., `workshop=enterprise-inference:NoSchedule`) and add a matching toleration to `ResourceFlavor` / pod specs.

### E. Kueue Orchestration Requirements
1. **Frameworks:** Confirm **`deployment`** and **`batch/job`** integrations are active. *(Kueue v0.15+ enables `deployment` by default and dynamically admits/releases HPA-scaled pods.)*
   * Lab manifests set `kueue.x-k8s.io/queue-name` on **`Deployment.metadata.labels`** AND **`Job.metadata.labels`**.
2. **Reference `ResourceFlavor` + `ClusterQueue` + `LocalQueue`:** *(Use `kueue.x-k8s.io/v1beta2` on Kueue `v0.20+` — Kueue `v0.21` removed `v1beta1`; use `v1beta1` only on older Kueue installs. Keep a separate CPU-only flavor/queue `workshop-cpu-lq` so CPU-only `smoke-test` / `benchmark` Jobs don't inherit the GPU flavor's `nodeLabels` and get blocked by `nvidia.com/gpu:NoSchedule`!)*
   ```yaml
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: ResourceFlavor
   metadata:
     name: a3-mega-h100
   spec:
     nodeLabels:
       cloud.google.com/gke-accelerator: nvidia-h100-mega-80gb
   ---
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: ResourceFlavor
   metadata:
     name: cpu-default
   spec: {}
   ---
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: ClusterQueue
   metadata:
     name: workshop-a3-mega-cq
   spec:
     namespaceSelector:
       matchLabels:
         workshop: enterprise-a3-mega
     resourceGroups:
       - coveredResources: ["cpu", "memory", "ephemeral-storage", "nvidia.com/gpu"]
         flavors:
           - name: a3-mega-h100
             resources:
               - name: "cpu"
                 nominalQuota: "3200"
               - name: "memory"
                 nominalQuota: "28000Gi"
               - name: "ephemeral-storage"
                 nominalQuota: "15000Gi"
               - name: "nvidia.com/gpu"
                 nominalQuota: "128"     # 16 users x 8 GPUs (or 32-64 for minimal-2gpu)
   ---
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: ClusterQueue
   metadata:
     name: workshop-cpu-cq
   spec:
     namespaceSelector:
       matchLabels:
         workshop: enterprise-a3-mega
     resourceGroups:
       - coveredResources: ["cpu", "memory"]
         flavors:
           - name: cpu-default
             resources:
               - name: "cpu"
                 nominalQuota: "128"
               - name: "memory"
                 nominalQuota: "512Gi"
   ---
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: LocalQueue
   metadata:
     name: workshop-gpu-lq
     namespace: user-01                 # Repeat per namespace (or once in shared namespace)
   spec:
     clusterQueue: workshop-a3-mega-cq
   ---
   apiVersion: kueue.x-k8s.io/v1beta2
   kind: LocalQueue
   metadata:
     name: workshop-cpu-lq
     namespace: user-01                 # Repeat per namespace; export KUEUE_CPU_QUEUE=workshop-cpu-lq
   spec:
     clusterQueue: workshop-cpu-cq
   ```
3. **CPU-Only Jobs (`smoke-test`, `vllm bench serve`, `ab-benchmark`):** Point `KUEUE_CPU_QUEUE` to `workshop-cpu-lq` (backed by `cpu-default` with no GPU `nodeLabels`) so CPU-only Jobs schedule onto standard CPU nodes even when `manageJobsWithoutQueueName: true`.
4. **Preemption Protection:** Optionally provide a `WorkloadPriorityClass` (`KUEUE_PRIORITY_CLASS`) so background training runs don't evict live workshop inference pods.

### F. Attendee RBAC (Notice: **No `pods/exec`** Required!)
Inside their assigned namespace, attendees need:
* Core/Apps/Autoscaling/Batch: `pods` (`get/list/watch`), `pods/log`, `services`, `configmaps`, `secrets`, `deployments`, `deployments/scale`, `horizontalpodautoscalers`, `jobs`
* Gateway API & GAIE: `httproutes.gateway.networking.k8s.io`, `inferencepools.inference.networking.k8s.io`, `inferenceobjectives.inference.networking.x-k8s.io`, `healthcheckpolicies.networking.gke.io`
* Kueue (read-only): `get`/`list`/`watch` on `localqueues.kueue.x-k8s.io`, `workloads.kueue.x-k8s.io`
* **Note on `helm upgrade --install inferencepool`:** Required for **Lab 1** (installing EPP) and **Lab 2** (`toggle_epp_weights.sh` updating `EndpointPickerConfig` weights!). Test with a non-admin attendee via `--test-user` before the workshop.
* **Cloud Monitoring Viewer (`roles/monitoring.viewer`):** Grant to the training group on the GCP project so attendees can open the **vLLM** and **GKE Inference Gateway** dashboards during **Lab 2**!

### G. Registry & Hugging Face Rate-Limit Mitigation (10–15 Concurrent Users)
Mirroring images to your Enterprise Artifact Registry avoids Docker Hub `429` throttling when 10–15+ users pull simultaneously:
* `vllm/vllm-openai:v0.34.0` *(pinned & empirically verified on `a3-megagpu-8g` with Gemma 4 E2B + Nemotron 3 Nano 4B)*
* `python:3.11-slim` *(used by `smoke_test_job.sh` and `run_ab_benchmark.sh`)*
* `curlimages/curl:8.11.1` *(optional — only if using `deploy_lab1.sh --with-curl-pod`)*
* GAIE `v1.3.1` OCI Helm charts:
  * `oci://registry.k8s.io/gateway-api-inference-extension/charts/inferencepool`
  * `oci://registry.k8s.io/gateway-api-inference-extension/charts/body-based-routing`
* Models: `google/gemma-4-E2B-it`, `nvidia/NVIDIA-Nemotron-3-Nano-4B-BF16` *(and optionally `google/gemma-4-31B-it`, `google/gemma-4-26B-A4B-it`)*

---

## 4. 10-Point Verification Checklist (Pre-Workshop Dry Run)

| # | Check | Pass Criteria |
| :-: | :--- | :--- |
| **1** | **Nodes & GPUs** | Ready `a3-megagpu-8g` nodes (Reserved or Spot) with `8` allocatable `nvidia-h100-mega-80gb` each; any custom taints documented |
| **2** | **GKE 1.34+ & GAIE `v1.3.1` CRDs** | `inferencepools.inference.networking.k8s.io` + `inferenceobjectives.inference.networking.x-k8s.io` installed |
| **3** | **Shared `Gateway` & `bbr`** | `Programmed=True`, private IP assigned, `allowedRoutes` allows `workshop: enterprise-a3-mega`, `bbr` pod `1/1 Running` |
| **4** | **Kueue Controller & Queues** | `deployment` & `batch/job` active, `LocalQueue`s (`workshop-gpu-lq` & `workshop-cpu-lq`) `Active=True`, free GPU quota ≥ `8 × attendees` |
| **5** | **Attendee RBAC + Monitoring** | `--test-user` passes (no `pods/exec` needed!), attendees cannot delete shared `Gateway`, and have `roles/monitoring.viewer` for dashboards |
| **6** | **GMP (`gmp-system`) & HPA Metrics** | `external.metrics.k8s.io/v1beta1` HTTP 200; Stackdriver adapter running with `roles/monitoring.viewer`; `gmp-system` collector healthy |
| **7** | **Egress / Image & HF Pulls** | Fast pull of `vllm/vllm-openai:v0.34.0`, `python:3.11-slim`, GAIE `v1.3.1` charts, and HF weights (or internal Artifact Registry / GCS mirror) |
| **8** | **2-User Shared Gateway Canary** | Deploy `user-01` **and** `user-02` simultaneously; `smoke_test_job.sh` returns distinct responses with zero route collisions |
| **9** | **Lab 2 EPP Weight Toggle + HPA** | `toggle_epp_weights.sh --mode misconfigured` / `cache-optimized` restarts EPP cleanly; `vllm bench serve` exercises prefix-cache routing & HPA through Kueue |
| **10** | **Clean Teardown** | `cleanup_lab1.sh` releases all GPUs without touching shared `Gateway`/`bbr` |

---

## 5. Workshop-Day Troubleshooting Quick Reference

| Symptom | Root Cause | Fast Fix |
| :--- | :--- | :--- |
| Pods stuck `Pending` with `schedulingGates: [kueue.x-k8s.io/admission]` | Wrong `kueue.x-k8s.io/queue-name`, missing `LocalQueue`, or `ClusterQueue` full | `kubectl describe workload -n $NS`; verify `kubectl get lq -n $NS` |
| `smoke-test` or `benchmark` Job stuck `Suspended` | Kueue `manageJobsWithoutQueueName: true` blocking CPU-only Jobs | Set `export KUEUE_CPU_QUEUE=<valid-queue>` and check CPU/memory quota |
| `HTTPRoute` `Accepted: False (NotAllowedByListeners)` | Namespace missing label `workshop=enterprise-a3-mega` or Gateway `allowedRoutes` = `Same` | `kubectl label ns $NS workshop=enterprise-a3-mega` and check Gateway listener |
| `HTTP/1.1 404 Not Found` from Gateway | JSON `"model"` doesn't match `${USER_TAG}/${MODEL_ID}` or `bbr` unhealthy | Pass `"model": "${SERVED_MODEL_A}"`; check `kubectl get pods -n $GATEWAY_NS -l app=body-based-router` |
| `helm upgrade` fails on `toggle_epp_weights.sh` | Attendee lacks RBAC on `ConfigMap`/`Deployment`/`GCPBackendPolicy` in `$NS` | Grant namespace-scoped role and verify with `--test-user` before the workshop |
| HPA stays at `2` with `FailedGetExternalMetric` (404) | GMP RBAC missing or no traffic scraped yet | Wait ~2 min after load starts; check `gmp-system-collector-secret-read` RoleBinding |
| Image / HF `429 Too Many Requests` | Many concurrent pulls over shared NAT | Mirror images in Artifact Registry & pre-stage weights in GCS (or stagger in 2 waves) |

---

## 6. Parameter Handoff Form (Enterprise Multi-Tenant Setup)

| Parameter (`config.env`) | Confirmed Value | Owner |
| :--- | :--- | :--- |
| `PROJECT_ID` | | Cloud Admin |
| `CLUSTER_NAME` / `CLUSTER_LOCATION` | | Platform / Infra AI |
| `NODE_POOL_NAME` / Any Custom Node Taint | | Platform / Infra AI |
| Namespace Mode *(per-user `user-01..16` vs. single shared NS)* | | Platform / Workshop Lead |
| `GATEWAY_NS` / `GATEWAY_NAME` / Internal `GW_IP` | | Networking / Platform |
| `KUEUE_LOCAL_QUEUE` / `KUEUE_CPU_QUEUE` | | Platform / Infra AI |
| `KUEUE_PRIORITY_CLASS` *(optional)* | | Platform / Infra AI |
| Mirrored `VLLM_IMAGE` *(optional)* | | Platform / Security |
