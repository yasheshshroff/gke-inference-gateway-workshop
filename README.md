# Enterprise GKE Inference Gateway Workshop (`a3-megagpu-8g`)

Hands-on technical workshop and reusable deployment kit for production LLM inference on **Google Kubernetes Engine (GKE Standard 1.34+)** powered by **GKE Inference Gateway (`GAIE v1.3.1`)**, **vLLM (`v0.34.0`)**, **Kueue**, and **NVIDIA H100 Mega 80GB (`a3-megagpu-8g`)** GPUs.

---

## Purpose of This Workshop

This repository demonstrates how to design, operate, benchmark, and troubleshoot **enterprise-grade, inference-aware LLM serving on GKE** with three core goals:

1. **Showcase GKE Inference Gateway (`GAIE v1.3.1`):**
   - Route multiple LLMs behind a **single internal Regional L7 Gateway (`gke-l7-rilb`)** using **Body-Based Routing (`BBR`)** (`model` JSON field → `X-Gateway-Model-Name` header).
   - Optimize **TTFT** and **decode jitter (ITL)** using **Endpoint Picker (`EPP`)** scorers (`prefix-cache-scorer`, `kv-cache-utilization-scorer`, `queue-scorer`) and prove the delta empirically with paired A/B benchmarks.
   - Autoscale GPU serving replicas via **KV-cache-driven HPA** integrated with **Google Cloud Managed Service for Prometheus (GMP)** and **Kueue**.
   - Perform **zero-downtime live model switching** (e.g., dense vs. MoE, `TP=1` → `TP=2` NVLink) inside a fixed GPU quota, plus optional **Cloud Model Armor** inline prompt/response screening.
2. **Leverage Spot GPU Instances for Cost-Efficient Labs & Benchmarking:**
   - Includes a complete **Spot `a3-megagpu-8g` lifecycle runbook** ([`Getting_started_with_spot.md`](./Getting_started_with_spot.md)) so teams can spin up an 8× H100 Mega Spot node pool on demand, run full multi-replica and `TP=2` benchmarks, and delete the node pool afterward to stop GPU spend while keeping the cluster control plane, Gateway, and Kueue configuration intact.
3. **Support Both Enterprise Multi-Tenant Clusters and Standalone Environments:**
   - **Enterprise Shared Environment *(Default — `GATEWAY_MODE=shared`)*:** Designed for locked-down enterprise GKE clusters where a Platform/Infra team pre-provisions a shared internal Gateway, Kueue `ClusterQueue`/`LocalQueue` GPU quotas (`8` GPUs/attendee), least-privilege RBAC (**zero `kubectl exec`**, **zero `JobSet`**), namespace-prefixed model names (`user-XX/<model>`), and optional model-origin compliance guardrails.
   - **Standalone / Personal Environment *(Optional — `GATEWAY_MODE=shared` or `per-user`)*:** Any engineer can bootstrap the full stack in their own GCP project on a single Spot `a3-megagpu-8g` node using [`Getting_started_with_spot.md`](./Getting_started_with_spot.md) and `./00_admin_cluster_prep.sh`.

---

## Architecture Overview

```mermaid
flowchart LR
  Client["Client / Benchmark Job | Kueue: workshop-cpu-lq"] --> GW
  subgraph SharedGW["Gateway Namespace (inference-gateway | or $NS in per-user mode)"]
    GW["Internal L7 Gateway: vllm-ilb | gke-l7-rilb, private VPC IP"]
    BBR["Body-Based Router (BBR v1.3.1) | JSON model -> X-Gateway-Model-Name"]
    GW --> BBR
  end
  subgraph TenantNS["Attendee Namespace (user-XX | 8-GPU Kueue Quota)"]
    HR["HTTPRoute (route-pool-a / route-pool-b) | Matches user-XX/model"]
    EPP["InferencePool + EPP (v1.3.1) | prefix-cache, kv-cache, queue scorers"]
    HPA["HPA (External GMP Metric) | inference_pool_average_kv_cache_utilization"]
    PA["vLLM Pool A (H100 Mega GPUs)"]
    PB["vLLM Pool B (H100 Mega GPUs)"]
    BBR --> HR --> EPP
    EPP --> PA
    EPP --> PB
    HPA -. "Scales via Kueue" .-> PA
  end
```

---

## Choose Your Deployment Path

| Path | Who It's For | Start Here |
| :--- | :--- | :--- |
| **1. Enterprise Platform Admin** | Infra/MLOps engineers preparing a shared multi-tenant cluster for 10–16+ attendees | [`INFRA_PREFLIGHT_GUIDE.md`](./INFRA_PREFLIGHT_GUIDE.md) → `./00_admin_cluster_prep.sh` → `./scripts/preflight_check.sh` |
| **2. Workshop Attendee (Enterprise Cluster)** | ML/Platform engineers running Labs 1 & 2 on an already-prepared cluster | [`lab1_inference_gateway.md`](./lab1_inference_gateway.md) → [`lab2_monitoring_troubleshooting.md`](./lab2_monitoring_troubleshooting.md) |
| **3. Standalone / Personal Spot Environment** | Engineers running the full workshop in their own GCP project on a 1-node Spot `a3-megagpu-8g` pool | [`Getting_started_with_spot.md`](./Getting_started_with_spot.md) → [`lab1_inference_gateway.md`](./lab1_inference_gateway.md) → [`lab2_monitoring_troubleshooting.md`](./lab2_monitoring_troubleshooting.md) |

---

## Repository Contents

| File | Description |
| :--- | :--- |
| [`INFRA_PREFLIGHT_GUIDE.md`](./INFRA_PREFLIGHT_GUIDE.md) | Enterprise platform readiness checklist (GKE 1.34+ CRDs, shared `gke-l7-rilb` Gateway + BBR, Kueue `v1beta2`, RBAC without `pods/exec`, Artifact Registry mirroring) |
| [`Getting_started_with_spot.md`](./Getting_started_with_spot.md) | End-to-end runbook for spinning up a 1-node Spot `a3-megagpu-8g` pool in your own project and tearing it down afterward |
| [`lab1_inference_gateway.md`](./lab1_inference_gateway.md) | **Lab 1 (45 min):** Deploy vLLM Pool A + Pool B, InferencePool + EPP, HTTPRoute, job-based smoke tests, live model switching, and optional Cloud Model Armor |
| [`lab2_monitoring_troubleshooting.md`](./lab2_monitoring_troubleshooting.md) | **Lab 2 (45 min):** Cloud Monitoring dashboards, baseline TTFT/TPOT/ITL & HPA benchmarking, EPP prefix-cache routing experiment (B2 vs. B3), Gateway vs. Round-Robin A/B test, and 4-point troubleshooting drill |
| [`attendee_troubleshooting_guide.md`](./attendee_troubleshooting_guide.md) | Quick-reference symptom → diagnostic → fix table for live workshop sessions |
| [`00_admin_cluster_prep.sh`](./00_admin_cluster_prep.sh) | Idempotent cluster bootstrapper (GAIE CRDs, shared Gateway + BBR, Kueue queues, namespaces, GPU quotas, `PodMonitoring/vllm-metrics`, custom Cloud Monitoring dashboard) |
| [`config.env`](./config.env) | Central configuration and pluggable model profiles (`fast`, `enterprise-prod`, `large-tp`, `minimal-2gpu`, `custom`) |
| [`scripts/preflight_check.sh`](./scripts/preflight_check.sh) | Automated cluster & attendee RBAC readiness audit (`--test-user`, `--e2e-canary`) |
| [`scripts/deploy_lab1.sh`](./scripts/deploy_lab1.sh) | One-command Lab 1 deployment (Pool A + Pool B + EPP + HTTPRoutes + HPAs) |
| [`scripts/smoke_test_job.sh`](./scripts/smoke_test_job.sh) | Zero-`kubectl-exec` `batch/v1` `Job` multi-model smoke test (including `HTTP 404` unknown-model verification) |
| [`scripts/switch_model.sh`](./scripts/switch_model.sh) | Quota-safe `Recreate` live model switcher (updates Deployment, HPA, and HTTPRoute atomically) |
| [`scripts/toggle_epp_weights.sh`](./scripts/toggle_epp_weights.sh) | Switches EPP `EndpointPickerConfig` between `misconfigured`, `balanced`, and `cache-optimized` and restarts EPP to reload the ConfigMap |
| [`scripts/run_ab_benchmark.sh`](./scripts/run_ab_benchmark.sh) | A/B benchmark comparing GKE Inference Gateway vs. naive round-robin Kubernetes `Service` |
| [`scripts/cleanup_lab1.sh`](./scripts/cleanup_lab1.sh) | Cleanly tears down namespace resources without touching the shared Gateway or BBR |

---

## Model Profiles (`config.env`)

| Profile | Pool A Model (`TP`, Replicas) | Pool B Model (`TP`, Replicas) | Peak GPUs | Best For |
| :--- | :--- | :--- | :---: | :--- |
| **`fast`** *(default)* | `google/gemma-4-E2B-it` (`TP=1`, `2→4`) | `nvidia/NVIDIA-Nemotron-3-Nano-4B-BF16` (`TP=1`, `2`) | `6 / 8` | Fastest Hugging Face pulls (~2–3 min), live HPA & multi-model routing |
| **`enterprise-prod`** | `google/gemma-4-31B-it` (`TP=2`, `1→2`) | `google/gemma-4-26B-A4B-it` (`TP=1`, `2`) | `6 / 8` | Production dense (`TP=2` NVLink) vs. MoE comparison |
| **`large-tp`** | `meta-llama/Llama-3.3-70B-Instruct` (`TP=4`, `1`) | `google/gemma-4-E2B-it` (`TP=1`, `2`) | `6 / 8` | 4-GPU NVLink tensor parallelism |
| **`minimal-2gpu`** | `google/gemma-4-E2B-it` (`TP=1`, `1`) | `nvidia/NVIDIA-Nemotron-3-Nano-4B-BF16` (`TP=1`, `1`) | `2 / 8` | Low-footprint smoke tests |

---

## Verified Benchmark Highlight (Lab 2 Exercise B)

Measured on **`4 × TP=2` `google/gemma-4-31B-it`** (`8×` H100 Mega 80GB Spot node) across 40 unique ~3.2k-token shared-prefix contexts × 4 turns (160 prompts, cold KV cache per run):

| Metric | Prefix-Blind (`misconfigured`) | Prefix-Aware (`prefix-cache-scorer: 5`) | Improvement |
| :--- | :---: | :---: | :---: |
| **Median TTFT** | `637.73 ms` | **`66.43 ms`** | **`9.6×` faster (-89.6%)** |
| **Mean TTFT** *(incl. cold turn 0)* | `614.88 ms` | **`241.74 ms`** | **`2.54×` faster (-60.7%)** |
| **P99 ITL (Decode Jitter)** | `183.19 ms` | **`24.95 ms`** | **`7.3×` smoother (-86.4%)** |
| **Total Token Throughput** | `27,580 tok/s` | **`38,989 tok/s`** | **`+41.4%` higher** |

---

## Prerequisites

- **GKE Standard `1.34+`** cluster with `a3-megagpu-8g` (Spot or Reserved) GPU nodes, Gateway API enabled, and Managed Prometheus (`gmp-system`) enabled.
- Local CLI tools: `gcloud`, `kubectl`, `helm` (`v3.14+`), and `jq`.
- A Hugging Face read token (`HF_TOKEN`) with license acceptance for the models in your chosen profile (stored in Kubernetes Secret `hf-secret`).
