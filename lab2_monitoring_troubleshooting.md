# Lab 2: Inference Monitoring, Performance Tuning & Troubleshooting Bottlenecks

* **Estimated Time:** 45 Minutes
* **Prerequisite:** Completed **Lab 1** (`Pool A` & `Pool B` running in `${NS}` behind the shared internal `gke-l7-rilb` Gateway, managed by **Kueue**)
* **Why This Lab:** Directly covers **how to read inference telemetry, detect routing misconfigurations, and troubleshoot bottlenecks** on GKE Inference Gateway (`v1.3.1`).
* **Zero `kubectl exec` / Zero `JobSet`:** Every benchmark runs as a standard `batch/v1` `Job` admitted by **Kueue**.

---

## Learning Objectives

1. **Read core LLM serving metrics** (**TTFT**, **TPOT**, **ITL**, KV-cache utilization, request queue depth, and prefix-cache hit ratio) in Managed Prometheus dashboards.
2. **Observe live HPA scale-out & scale-in (`2 → 4 → 2` replicas)** through **Kueue**.
3. **See EPP routing misconfiguration live:** Compare **`prefix-cache-scorer` disabled (`misconfigured`)** vs. **high prefix affinity (`cache-optimized`, `weight: 5`)** on a shared-system-prompt workload — watching prefix-cache hit ratios jump and TTFT drop!
4. **Compare KV-cache-aware Inference Gateway vs. naive round-robin `Service`** under variable-length prompts (`FiscalNote/billsum`).
5. **Practice a 4-point troubleshooting drill** covering Kueue `schedulingGates`, Gateway `HTTPRoute` conditions, BBR `404`s, and HPA external metrics.

---

## Open Your Three Cloud Monitoring Dashboards

Set the time range to **Last 15 minutes**, enable auto-refresh (`30s`), and filter by your namespace (`${NS}`):

1. **vLLM Prometheus Overview** *(TTFT, TPOT, throughput, per-pod KV cache & waiting queue — built-in GKE template)*:
   - **Console path:** `Monitoring → Dashboards → Sample Library` → search **`vLLM`** → **`vLLM Prometheus Overview`**
   - **Shows:** TTFT, TPOT, throughput, prefix-cache hit rate, per-pod KV-cache utilization, and waiting request queue.

2. **GKE Inference Gateway Prometheus Overview** *(request rate, EPP latency, **Prefix Cache Indexer hit ratio** — built-in GKE template)*:
   - **Console path:** `Monitoring → Dashboards → Sample Library` → search **`inference`** → **`GKE Inference Gateway Prometheus Overview`**
   - **Shows:** Request rate per `InferencePool`, EPP routing latency, **Prefix Cache Indexer hit ratio**, and pool-level average KV-cache utilization.

3. **GKE Inference Gateway Workshop (a3-mega)** *(custom dashboard created by `00_admin_cluster_prep.sh`)*:
   - **Console path:** `Monitoring → Dashboards → Custom` → **`GKE Inference Gateway Workshop (a3-mega)`**
   - **Shows:** Side-by-side per-pod comparison of `vllm:kv_cache_usage_perc`, `inference_pool_average_kv_cache_utilization` (HPA metric), `vllm:num_requests_waiting`, and `vllm:request_queue_time_seconds` (P95).

*(On all 3 dashboards, set time range to **Last 15 minutes**, enable **30s auto-refresh**, and filter **Namespace = `${NS}`**.)*

---

## Pre-Lab Architecture & Required Pod/Replica Topology

Before running Exercise A, understand the exact pod, GPU, and HPA topology required inside your **8-GPU Kueue quota** (`workshop-a3-mega-cq`):

```mermaid
flowchart LR
  subgraph Client["Client Jobs (Kueue: workshop-cpu-lq)"]
    J1["Exercise A: benchmark Job | concurrency=150, 1500 prompts"]
    J2["Exercise B: prefix-bench Job | concurrency=32, 240 prompts, ~3k tok"]
  end

  subgraph SharedGW["Shared Gateway Namespace (inference-gateway)"]
    GW["Internal Gateway: vllm-ilb | gke-l7-rilb, 1 IP"]
    BBR["Body-Based Router (BBR) | JSON model -> X-Gateway-Model-Name"]
  end

  subgraph UserNS["Attendee Namespace (user-XX | Quota: 8x H100 Mega)"]
    HR["HTTPRoute: route-pool-a-user-XX | Matches SERVED_MODEL_A"]
    EPP["InferencePool + EPP (1 CPU pod) | Scorers: queue, kv-cache, prefix-cache"]
    HPA["HPA: vllm-pool-a-user-XX | fast: min=2 max=4 (TP=1) | enterprise-prod: min=1 max=2 (TP=2)"]
    PA["Pool A: vllm-pool-a-user-XX | fast: gemma-4-E2B-it (TP=1, 8k) | enterprise-prod: gemma-4-31B-it (TP=2, 32k)"]
    PB["Pool B: vllm-pool-b-user-XX (Idle/Live) | 2 pods x TP=1 = 2 GPUs"]
  end

  J1 --> GW
  J2 --> GW
  GW --> BBR --> HR --> EPP --> PA
  HPA -. "Scales Pool A (60s scaleDown window)" .-> PA
```

### GPU Budget & Replica Matrix (Must Stay `<= 8 GPUs`)

| Profile | Pool A Model (`TP`) | Exercise A Replicas (HPA) | Exercise B Steady Replicas | Pool B GPUs | Peak GPUs Used |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **`fast`** *(Lab 1 default)* | `google/gemma-4-E2B-it` (`TP=1`) | `2 → 4 → 2` (`2–4` GPUs) | **`4` pods** (`4` GPUs, pin HPA `min=4`) | `2` GPUs | **6 / 8 GPUs** |
| **`enterprise-prod`** *(after Task 4.5)* | `google/gemma-4-31B-it` (`TP=2`) | `1 → 2 → 1` (`2–4` GPUs) | **`2` pods** (`4` GPUs, pin HPA `min=2`) *(or `4` pods if Pool B scaled to `0`)* | `2` GPUs | **6 / 8 GPUs** |

---

## Step 0: Ground-Truth Verification (Auto-Sync Shell to Live Cluster)

> It's important to set certain env variables correctly during this lab. This step ensures you are starting with the right configuration. 
> 1. Run with `prod` -- this ensures the larger models that picked up so that the config changes will show a difference in TTFT results. 
> 2. set the model variables correctly 

Run this before every exercise (B2, B3), it reads the live model directly from Kubernetes (`Deployment` + `HTTPRoute` + `HPA`) and fails if anything is out of sync.

```bash
# 1. Clear sticky model env vars and load cluster/namespace defaults
unset MODEL_A MODEL_B SERVED_MODEL_A SERVED_MODEL_B
source ./config.env

# 2. Read ground truth directly from live Kubernetes objects (NOT from PROFILE!)
export GW_IP="$(kubectl get "gateway/${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}')"
LIVE_DEPLOY_ARGS="$(kubectl get deploy "${POOL_A_NAME}" -n "${NS}" -o jsonpath='{.spec.template.spec.containers[0].args[*]}')"
export MODEL_A="$(echo "${LIVE_DEPLOY_ARGS}" | tr ' ' '\n' | sed -n 's/^--model=//p')"
export SERVED_MODEL_A="$(echo "${LIVE_DEPLOY_ARGS}" | tr ' ' '\n' | sed -n 's/^--served-model-name=//p')"
LIVE_TP="$(echo "${LIVE_DEPLOY_ARGS}" | tr ' ' '\n' | sed -n 's/^--tensor-parallel-size=//p')"
LIVE_MAX_LEN="$(echo "${LIVE_DEPLOY_ARGS}" | tr ' ' '\n' | sed -n 's/^--max-model-len=//p')"
LIVE_ROUTE_MODEL="$(kubectl get httproute "${ROUTE_A_NAME}" -n "${NS}" -o jsonpath='{.spec.rules[0].matches[0].headers[0].value}')"
LIVE_REPLICAS="$(kubectl get deploy "${POOL_A_NAME}" -n "${NS}" -o jsonpath='{.status.readyReplicas}/{.spec.replicas}')"
LIVE_HPA="$(kubectl get hpa "${POOL_A_NAME}" -n "${NS}" -o jsonpath='min={.spec.minReplicas} max={.spec.maxReplicas} cur={.status.currentReplicas}')"

echo "================================================================"
echo "  Namespace       : ${NS} (User=${USER_TAG})"
echo "  Gateway IP      : http://${GW_IP}:${GATEWAY_PORT} (ns=${EFFECTIVE_GATEWAY_NS})"
echo "  Pool A Live     : ${POOL_A_NAME} | Replicas=${LIVE_REPLICAS} | TP=${LIVE_TP:-1} | max-len=${LIVE_MAX_LEN}"
echo "  HPA Status      : ${LIVE_HPA}"
echo "  Deployment Model: ${MODEL_A} (served as: ${SERVED_MODEL_A})"
echo "  HTTPRoute Match : ${LIVE_ROUTE_MODEL}"
echo "================================================================"

# 3. Fail-fast guardrails (prevents HTTP 404 / empty GW_IP errors before launching Jobs)
test -n "${GW_IP}" || { echo "ERROR: GW_IP is empty!"; exit 1; }
test -n "${MODEL_A}" || { echo "ERROR: Could not read --model from ${POOL_A_NAME}!"; exit 1; }
if [[ "${SERVED_MODEL_A}" != "${LIVE_ROUTE_MODEL}" ]]; then
  echo "ERROR: Deployment served-model-name ('${SERVED_MODEL_A}') != HTTPRoute match ('${LIVE_ROUTE_MODEL}')!"
  echo "Fix: Run ./scripts/switch_model.sh or patch HTTPRoute ${ROUTE_A_NAME} before benchmarking."
  exit 1
fi
echo "OK: Shell env is synced to live cluster and Deployment matches HTTPRoute."
```

---

## Exercise A. Baseline TTFT/TPOT/ITL Benchmark & Live HPA (`2 → 4 → 2`) (15 min)

1. Submit an in-cluster **`vllm bench serve`** `Job` (labeled with your Kueue queue `${KUEUE_CPU_QUEUE}`):

```bash
kubectl delete job "benchmark-${USER_TAG}" -n "${NS}" --ignore-not-found=true
kubectl apply -f - <<EOF
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: benchmark-data-${USER_TAG}
  namespace: ${NS}
data:
  data.jsonl: |
    {"prompt": "Peter has 25 apples to sell. He sells the first 10 for \$1 each, 10 more for \$0.75 each and the last 5 for \$0.50 each. How much money does he make?"}
    {"prompt": "What are the top 5 most popular programming languages? Please be brief."}
    {"prompt": "Summarize the engineering trade-offs between tensor parallelism and pipeline parallelism on 8-GPU NVLink nodes."}
    {"prompt": "Explain how KV-cache prefix caching reduces Time-to-First-Token (TTFT) for long system prompts."}
    {"prompt": "List five key enterprise LLM serving reliability metrics and explain why low-latency prefix-cache routing matters at scale."}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: benchmark-${USER_TAG}
  namespace: ${NS}
  labels:
    app: benchmark-${USER_TAG}
    workshop-user: ${USER_TAG}
    kueue.x-k8s.io/queue-name: ${KUEUE_CPU_QUEUE}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app: benchmark-${USER_TAG}
        workshop-user: ${USER_TAG}
    spec:
      restartPolicy: Never
      containers:
        - name: job
          image: ${VLLM_IMAGE}
          command: ["/bin/sh", "-c"]
          args:
            - |
              pip install --root-user-action ignore -q pandas==2.3.2 datasets==4.0.0
              vllm bench serve \
                --backend vllm \
                --model "${MODEL_A}" \
                --served-model-name "${SERVED_MODEL_A}" \
                --host "${GW_IP}" \
                --port "${GATEWAY_PORT}" \
                --endpoint /v1/completions \
                --dataset-name custom \
                --dataset-path /tmp/data.jsonl \
                --temperature 0.7 \
                --top-p 0.95 \
                --max-concurrency 150 \
                --num-prompts 1500
          env:
            - name: HUGGING_FACE_HUB_TOKEN
              valueFrom:
                secretKeyRef:
                  name: hf-secret
                  key: hf_api_token
          resources:
            requests: { cpu: "2", memory: "6Gi" }
            limits: { cpu: "4", memory: "8Gi" }
          volumeMounts:
            - name: data-volume
              mountPath: /tmp
      volumes:
        - name: data-volume
          configMap:
            name: benchmark-data-${USER_TAG}
EOF
```

2. In **Terminal 1**, watch **HPA scale Pool A from `2 → 4` replicas** and see **Kueue admit the new pods**:

```bash
watch -n 5 "kubectl get hpa ${POOL_A_NAME} -n ${NS}; echo '---'; kubectl get pods -n ${NS} -l app=${POOL_A_NAME} -o wide; echo '---'; kubectl get workloads -n ${NS}"
```

3. In **Terminal 2**, stream the TTFT / TPOT / ITL summary (if Terminal 2 is a fresh tab, just `source ./config.env` first so `${NS}` and `${USER_TAG}` are defined):

```bash
source ./config.env
kubectl logs -f "job/benchmark-${USER_TAG}" -n "${NS}"
```

**Output**:
```text
============ Serving Benchmark Result ============
Successful requests:                     1500
Failed requests:                         0
Maximum request concurrency:             150
Benchmark duration (s):                  14.19
Total input tokens:                      53991
Total generated tokens:                  333769
Request throughput (req/s):              105.71
Output token throughput (tok/s):         23522.64
Peak output token throughput (tok/s):    26268.00
Peak concurrent requests:                274.00
Total token throughput (tok/s):          27327.70
---------------Time to First Token----------------
Mean TTFT (ms):                          216.94
Median TTFT (ms):                        201.70
P99 TTFT (ms):                           511.10
-----Time per Output Token (excl. 1st token)------
Mean TPOT (ms):                          5.17
Median TPOT (ms):                        5.10
P99 TPOT (ms):                           6.99
---------------Inter-token Latency----------------
Mean ITL (ms):                           5.13
Median ITL (ms):                         0.01
P99 ITL (ms):                            67.11
==================================================
```

**Watch output**
```text
Every 5.0s: kubectl get hpa vllm-pool-a-user-01 -n user-01; echo '---'; kubectl get pods -n user-01 -l app=vllm-pool-a-user-01 -o wide; echo '---'; kubectl get workloads -n user-01

NAME                  REFERENCE                        TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
vllm-pool-a-user-01   Deployment/vllm-pool-a-user-01   0/10m (avg)   2         4         2          5h42m
---
NAME                                   READY   STATUS    RESTARTS   AGE     IP            NODE                                              NOMINATED NODE   READINESS GATES
vllm-pool-a-user-01-6776fd7cb6-b9vh9   1/1     Running   0          5h42m   10.244.0.27   gke-enterprise-a3-mega-spot-pool-node-01          <none>           <none>
vllm-pool-a-user-01-6776fd7cb6-gr8z8   1/1     Running   0          5h42m   10.244.0.28   gke-enterprise-a3-mega-spot-pool-node-01          <none>           <none>
---
NAME                                             QUEUE             RESERVED IN           ADMITTED   FINISHED   AGE
job-benchmark-89d13                              workshop-cpu-lq   workshop-cpu-cq       True       True       8h
job-benchmark-user-01-26597                      workshop-cpu-lq   workshop-cpu-cq       True       True       4m48s
pod-vllm-pool-a-user-01-6776fd7cb6-b9vh9-b0fc3   workshop-gpu-lq   workshop-a3-mega-cq   True                  5h42m
pod-vllm-pool-a-user-01-6776fd7cb6-gr8z8-1eab5   workshop-gpu-lq   workshop-a3-mega-cq   True                  5h42m
```


4. **Record your baseline numbers:**
   * Mean / P99 **TTFT (ms):** `______ / ______` *(compare against an interactive `<100 ms` enterprise SLA target!)*
   * Mean / P99 **TPOT (ms):** `______ / ______`
   * Output Token Throughput **(tok/s):** `______`
   * Peak `inference_pool_average_kv_cache_utilization`: `______`

### Analysis

Check that we have **`1,500 / 1,500` succeeded (`0` failures) in `14.19s`** for `google/gemma-4-E2B-it` (`fast` profile: `TP=1`, 2 replicas = 2× H100 Mega) behind the shared GKE Inference Gateway:

| Metric | Observed Value (`gemma-4-E2B-it`, `TP=1` × 2) | Class Talking Point |
| :--- | :---: | :--- |
| **Success Rate** | **1,500 / 1,500 (0 failed)** | Zero dropped requests or 5xx at `max-concurrency=150` through shared `gke-l7-rilb` + `bbr` + EPP |
| **Request / Output Throughput** | **105.7 req/s · 23,523 tok/s** *(peak 26,268 tok/s)* | 2× H100 Mega GPUs sustain >23k output tokens/sec (`27,328` total tok/s) with zero errors |
| **Median / Mean / P99 TTFT** | **201.7 ms / 216.9 ms / 511.1 ms** | At `150` concurrent requests (`274` peak in-flight), TTFT is dominated by scheduler queuing — sets up **Exercise B** (lower concurrency + prefix-cache routing) |
| **Median / Mean / P99 TPOT** | **5.10 ms / 5.17 ms / 6.99 ms** | **~196 tok/s per user** even at 150 concurrent requests with very tight tail latency! |
| **Median / Mean / P99 ITL** | **0.01 ms / 5.13 ms / 67.11 ms** | Smooth streaming decode; occasional `67 ms` P99 ITL jitter occurs when prefill batches interleave with decode |

```text
$ kubectl describe hpa "${POOL_A_NAME}" -n "${NS}"
Name:                                                                                                    vllm-pool-a-user-01
Namespace:                                                                                               user-01
Labels:                                                                                                  <none>
Annotations:                                                                                             <none>
CreationTimestamp:                                                                                       Fri, 11 Dec 2026 22:42:48 +0000
Reference:                                                                                               Deployment/vllm-pool-a-user-01
Metrics:                                                                                                 ( current / target )
  "prometheus.googleapis.com|inference_pool_average_kv_cache_utilization|gauge" (target average value):  0 / 10m
Min replicas:                                                                                            2
Max replicas:                                                                                            4
Behavior:
  Scale Up:
    Stabilization Window: 0 seconds
    Select Policy: Max
    Policies:
      - Type: Pods     Value: 4    Period: 15 seconds
      - Type: Percent  Value: 100  Period: 15 seconds
  Scale Down:
    Stabilization Window: 60 seconds
    Select Policy: Max
    Policies:
      - Type: Percent  Value: 100  Period: 15 seconds
Deployment pods:       2 current / 2 desired
Conditions:
  Type            Status  Reason            Message
  ----            ------  ------            -------
  AbleToScale     True    ReadyForNewScale  recommended size matches current size
  ScalingActive   True    ValidMetricFound  the HPA was able to successfully calculate a replica count from external metric prometheus.googleapis.com|inference_pool_average_kv_cache_utilization|gauge(&LabelSelector{MatchLabels:map[string]string{metric.labels.name: vllm-pool-a-user-01,},MatchExpressions:[]LabelSelectorRequirement{},})
  ScalingLimited  True    TooFewReplicas    the desired replica count is less than the minimum replica count
Events:           <none>
```
### Observation: Why HPA Stayed at `2` Replicas (`TARGETS: 0/10m` – `1m/10m`)
- **Too fast (`14.19s`):** `2 × TP=1` H100 Mega replicas tore through all 1,500 short (~36-token) prompts in **14.2 seconds** — finishing before a full EPP scrape (`10s`) + Managed Prometheus ingestion + HPA sync cycle (`15s`) could register sustained load.
- **Tiny KV-cache footprint (`1m/10m (avg)` = `~0.2%` pool-avg vs. `2.0%` scale-out threshold):** Because the HPA uses `type: AverageValue` (`HPA_KV_CACHE_TARGET=10m` in `config.env`), Kubernetes divides `inference_pool_average_kv_cache_utilization` by `currentReplicas` (`2`), meaning pool-average KV cache must exceed **`2.0%` (`20m`)** to scale out from `2` replicas. Short prompts on a 2B model barely touched the **~55 GiB** of free KV-cache HBM3 per H100 Mega (`~0.2% < 2.0%`), so HPA correctly kept `replicas=2`.
- **Want to watch HPA actually scale `2 → 4 → 2` live on H100 Mega?** Replace the `vllm bench serve` dataset flags in Step 1 with longer prompts (`--dataset-name random --random-input-len 2048 --random-output-len 512 --max-concurrency 200 --num-prompts 3000`) to hold pool-average KV cache above `2.0%` (`> 10m` per replica) for >60s.

Check the **3 Cloud Monitoring dashboards** now (`Last 15 minutes`, `namespace = user-01`) — the time spike will be clearly visible across **TTFT**, **TPOT**, **throughput**, and **KV-cache utilization**!

### Potential error - the custom dashboard may not show the changes. 
- **On an Enterprise project:** A Monitoring Admin (`roles/monitoring.editor` or `roles/monitoring.dashboardEditor`) can fix this in the UI:
  1. Hover over the bottom-right **`Per-Pod Queue Time`** tile → click the **pencil (Edit)** icon.
  2. Set **Alignment function** = **`delta`** and **Cross-series reducer** = **`95th percentile`**.
  3. Click **Apply** (autosave is on).

5. Clean up the completed job and verify HPA scales back down after ~60s (`stabilizationWindowSeconds: 60`):

```bash
kubectl describe hpa "${POOL_A_NAME}" -n "${NS}" | tail -n 12
kubectl delete job "benchmark-${USER_TAG}" -n "${NS}" --ignore-not-found=true
```

---

## Exercise B. EPP Routing Misconfiguration vs. Prefix-Cache-Aware Routing (15 min)

When serving real document-extraction or VLM agents, requests share **long repeated system prompts / document prefixes**. If the Inference Gateway's Endpoint Picker (`EPP`) is misconfigured (e.g., ignoring prefix affinity and routing strictly by queue depth), identical prefixes scatter across replicas and **KV-cache prefix hit rates collapse**, spiking **TTFT**.

### Step B1: Pin Steady Replicas on Pool A (Prevent HPA Scale-Down During Exercise B)

> **Why patch HPA instead of `kubectl scale`?** Because HPA (`vllm-pool-a-${USER_TAG}`) has `stabilizationWindowSeconds: 60`, a bare `kubectl scale --replicas=4` gets **scaled right back down to `minReplicas`** by HPA after 60 seconds of idle time! Patching HPA `minReplicas` holds the replica count steady for both B2 and B3 (staying within your 8-GPU quota: `4` pods for `TP=1`, or `2` pods for `TP=2`).

```bash
# Hold 4 pods if TP=1 (fast: 4 GPUs), or 2 pods if TP=2 (enterprise-prod: 4 GPUs)
TARGET_B_REPLICAS="$([[ "${LIVE_TP:-1}" -eq 1 ]] && echo 4 || echo 2)"
ORIG_MIN_REPLICAS="$(kubectl get hpa "${POOL_A_NAME}" -n "${NS}" -o jsonpath='{.spec.minReplicas}')"
echo "Pinning HPA ${POOL_A_NAME} minReplicas=${TARGET_B_REPLICAS} (was ${ORIG_MIN_REPLICAS}, TP=${LIVE_TP:-1})"
kubectl patch hpa "${POOL_A_NAME}" -n "${NS}" --type=merge -p "{\"spec\":{\"minReplicas\":${TARGET_B_REPLICAS}}}"
kubectl rollout status "deployment/${POOL_A_NAME}" -n "${NS}" --timeout=300s
kubectl get pods -n "${NS}" -l "app=${POOL_A_NAME}"
```


Note: In the section below, `toggle_epp_weights.sh` runs a `helm upgrade` on Pool A's `InferencePool` (`vllm-pool-a-user-01`) to reset the EPP's `EndpointPickerConfig` back to the **default `1:1:1` weights** (and restarts the EPP pod):

| Mode | `queue-scorer` | `kv-cache-utilization-scorer` | `prefix-cache-scorer` | Behavior |
| :--- | :---: | :---: | :---: | :--- |
| `misconfigured` (B2) | `5` | `1` | *(disabled)* | Ignores prefix cache; routes purely by queue |
| `cache-optimized` (B3) | `1` | `1` | **`5`** | Strongly pins repeat prefixes to one warm pod (can create hot-spotting on bursty single-prefix traffic) |
| **`balanced` (default)** | **`1`** | **`1`** | **`1`** | Equal blend of prefix affinity, queue depth, and KV-cache headroom — best general-purpose setting for Exercise C and normal traffic |


### Step B2: Run with **MISCONFIGURED** EPP (`prefix-cache-scorer` disabled)
```bash
./scripts/toggle_epp_weights.sh --ns "${NS}" --user-tag "${USER_TAG}" --slot a --mode misconfigured

# Launch an in-cluster vllm bench serve Job across 40 unique ~3,200-token Enterprise context prefixes × 4 turns (160 prompts)
# Fresh RUN_ID salt guarantees a cold KV cache at the start of each run; --disable-shuffle warms turn 0 before turns 1–3!
RUN_ID="b2-$(date +%s)"
kubectl delete job "prefix-bench-${USER_TAG}" -n "${NS}" --ignore-not-found=true
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: prefix-bench-${USER_TAG}
  namespace: ${NS}
  labels:
    app: prefix-bench-${USER_TAG}
    workshop-user: ${USER_TAG}
    kueue.x-k8s.io/queue-name: ${KUEUE_CPU_QUEUE}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app: prefix-bench-${USER_TAG}
        workshop-user: ${USER_TAG}
    spec:
      restartPolicy: Never
      containers:
        - name: bench
          image: ${VLLM_IMAGE}
          command: ["/bin/sh", "-c"]
          args:
            - |
              pip install --root-user-action ignore -q pandas==2.3.2 datasets==4.0.0
              python3 - <<'PY'
              import json
              run_id = "${RUN_ID}"
              # 40 unique ~3.2k-token prefixes x 4 turns = 160 prompts (fits inside both fast 8k and enterprise-prod 32k)
              with open("/tmp/shared_prefix.jsonl", "w") as f:
                  for turn in range(4):
                      for ctx_id in range(40):
                          prefix = (f"[Run {run_id} | Enterprise Knowledge Context {ctx_id}] " + " ".join(
                              f"enterprise_doc_{ctx_id}_section_{i}_telemetry_policy_check"
                              for i in range(150)
                          ))
                          prompt = f"{prefix}\nQuestion #{turn}: Summarize anomaly risk for context {ctx_id} in 3 bullets."
                          f.write(json.dumps({"prompt": prompt}) + "\n")
              PY
              vllm bench serve \
                --backend vllm \
                --model "${MODEL_A}" \
                --served-model-name "${SERVED_MODEL_A}" \
                --host "${GW_IP}" \
                --port "${GATEWAY_PORT}" \
                --endpoint /v1/completions \
                --dataset-name custom \
                --dataset-path /tmp/shared_prefix.jsonl \
                --disable-shuffle \
                --custom-output-len 64 \
                --max-concurrency 16 \
                --num-prompts 160
          env:
            - name: HUGGING_FACE_HUB_TOKEN
              valueFrom:
                secretKeyRef:
                  name: hf-secret
                  key: hf_api_token
          resources:
            requests: { cpu: "2", memory: "4Gi" }
            limits: { cpu: "2", memory: "4Gi" }
EOF
kubectl wait --for=condition=complete "job/prefix-bench-${USER_TAG}" -n "${NS}" --timeout=300s
echo "--- MISCONFIGURED (no prefix-cache-scorer, ${RUN_ID}) ---"
kubectl logs "job/prefix-bench-${USER_TAG}" -n "${NS}"
```

*Look at **vLLM Prometheus Overview** → Prefix Cache Hit Rate & TTFT, and **GKE Inference Gateway Overview** → Prefix Cache Indexer Hits!*

### Step B3: Switch EPP to **CACHE-OPTIMIZED** (`prefix-cache-scorer` weight = `5`) & Re-Run!
```bash
./scripts/toggle_epp_weights.sh --ns "${NS}" --user-tag "${USER_TAG}" --slot a --mode cache-optimized

# Re-run the exact same 160-prompt workload with a fresh RUN_ID salt (cold KV cache!)
# (Delete + fresh apply ensures Kueue admits a brand-new Workload cleanly)
RUN_ID="b3-$(date +%s)"
kubectl delete job "prefix-bench-${USER_TAG}" -n "${NS}" --ignore-not-found=true
kubectl apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: prefix-bench-${USER_TAG}
  namespace: ${NS}
  labels:
    app: prefix-bench-${USER_TAG}
    workshop-user: ${USER_TAG}
    kueue.x-k8s.io/queue-name: ${KUEUE_CPU_QUEUE}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 600
  template:
    metadata:
      labels:
        app: prefix-bench-${USER_TAG}
        workshop-user: ${USER_TAG}
    spec:
      restartPolicy: Never
      containers:
        - name: bench
          image: ${VLLM_IMAGE}
          command: ["/bin/sh", "-c"]
          args:
            - |
              pip install --root-user-action ignore -q pandas==2.3.2 datasets==4.0.0
              python3 - <<'PY'
              import json
              run_id = "${RUN_ID}"
              # 40 unique ~3.2k-token prefixes x 4 turns = 160 prompts (fresh run_id salt = cold start)
              with open("/tmp/shared_prefix.jsonl", "w") as f:
                  for turn in range(4):
                      for ctx_id in range(40):
                          prefix = (f"[Run {run_id} | Enterprise Knowledge Context {ctx_id}] " + " ".join(
                              f"enterprise_doc_{ctx_id}_section_{i}_telemetry_policy_check"
                              for i in range(150)
                          ))
                          prompt = f"{prefix}\nQuestion #{turn}: Summarize anomaly risk for context {ctx_id} in 3 bullets."
                          f.write(json.dumps({"prompt": prompt}) + "\n")
              PY
              vllm bench serve \
                --backend vllm \
                --model "${MODEL_A}" \
                --served-model-name "${SERVED_MODEL_A}" \
                --host "${GW_IP}" \
                --port "${GATEWAY_PORT}" \
                --endpoint /v1/completions \
                --dataset-name custom \
                --dataset-path /tmp/shared_prefix.jsonl \
                --disable-shuffle \
                --custom-output-len 64 \
                --max-concurrency 16 \
                --num-prompts 160
          env:
            - name: HUGGING_FACE_HUB_TOKEN
              valueFrom:
                secretKeyRef:
                  name: hf-secret
                  key: hf_api_token
          resources:
            requests: { cpu: "2", memory: "4Gi" }
            limits: { cpu: "2", memory: "4Gi" }
EOF
kubectl wait --for=condition=complete "job/prefix-bench-${USER_TAG}" -n "${NS}" --timeout=300s
echo "--- CACHE-OPTIMIZED (prefix-cache-scorer weight=5, ${RUN_ID}) ---"
kubectl logs "job/prefix-bench-${USER_TAG}" -n "${NS}"
```

### Verified Reference Output (`enterprise-prod`: `google/gemma-4-31B-it`, `4 × TP=2` = 8× H100 Mega)

| Metric | `misconfigured` (Queue-Only) | `cache-optimized` (`prefix=5`) | Delta / What Changed? |
| :--- | :---: | :---: | :--- |
| **Success Rate** | `160 / 160` (`0` failed) | `160 / 160` (`0` failed) | Identical `513,440` input / `10,240` output tokens |
| **Benchmark Duration** | `18.99 s` | **`13.43 s`** | **-29.3% faster** |
| **Request Throughput** | `8.43 req/s` | **`11.91 req/s`** | **+41.3% higher** |
| **Output Token Throughput** | `539.3 tok/s` | **`762.4 tok/s`** | **+41.4% higher** |
| **Total Token Throughput** | `27,580 tok/s` | **`38,989 tok/s`** | **+41.4% higher** |
| **Median TTFT** | `637.73 ms` | **`66.43 ms`** | **-89.6% (9.6× faster)** — warm pods skip ~3.2k-token prefill |
| **Mean TTFT** | `614.88 ms` | **`241.74 ms`** | **-60.7% (2.54× faster)** *(includes cold turn 0)* |
| **P99 TTFT** | `1,573.58 ms` | **`1,177.41 ms`** | **-25.2% faster** |
| **Mean TPOT** | `19.34 ms` | **`16.67 ms`** | **-13.8% faster** (~60 tok/s per user) |
| **P99 ITL** | `183.19 ms` | **`24.95 ms`** | **-86.4% (7.3× smoother)** — far less prefill-vs-decode interference |

### Analysis (Exercise B2 vs. B3)

1. **9.6× Lower Median TTFT (`637.7 ms → 66.4 ms`) & 2.54× Lower Mean TTFT (`614.9 ms → 241.7 ms`):**
   - Across `4` replicas of `gemma-4-31B-it` (`TP=2`), each cold ~3.2k-token prompt requires full prefill (~`600 ms`).
   - In **B2 (`misconfigured`)**, queue-only routing scatters turns 1–3 across all 4 pods (~75% chance of missing the warm pod), forcing repeated full prefills — so **Median TTFT stays stuck at `637.7 ms`**.
   - In **B3 (`cache-optimized`, `prefix-cache-scorer: 5`)**, turn 0 warms each of the 40 contexts on one pod (so Mean TTFT still includes 25% cold starts at `241.7 ms`), and EPP routes turns 1–3 back to that exact warm pod — vLLM skips ~3.2k tokens of prefill and drops **Median TTFT to `66.4 ms`**, well inside a `<100 ms` enterprise interactive SLA.
2. **7.3× Smoother Streaming Decode (`P99 ITL: 183.2 ms → 25.0 ms`):**
   - Redundant 3.2k-token prefills in B2 steal GPU compute from in-flight decode batches, causing `183 ms` inter-token stalls. Eliminating ~75% of redundant prefills in B3 cuts decode jitter by **86.4%**.
3. **+41.4% Higher Throughput on the Exact Same 8× H100 Mega GPUs (`27.6k → 39.0k` total tok/s):**
   - Prefix-aware routing turns wasted prefill FLOPs into real serving capacity — finishing the 160-prompt workload in `13.43s` instead of `18.99s` with zero extra hardware.
4. **Key Operational Takeaway (EPP Config Reload & Cold-Start Hygiene):**
   - Always restart the EPP pod (`kubectl rollout restart deployment/${POOL_NAME}-epp`) after updating `EndpointPickerConfig` via Helm — `scripts/toggle_epp_weights.sh` now enforces this automatically.
   - Always include a fresh `RUN_ID` salt in benchmark prefixes so B3 doesn't inherit B2's warm KV cache and mask the true routing delta.

*(Restore default balanced weights and original HPA `minReplicas` when finished:)*
```bash
./scripts/toggle_epp_weights.sh --ns "${NS}" --user-tag "${USER_TAG}" --slot a --mode balanced
kubectl patch hpa "${POOL_A_NAME}" -n "${NS}" --type=merge -p "{\"spec\":{\"minReplicas\":${ORIG_MIN_REPLICAS:-2}}}"
kubectl delete job "prefix-bench-${USER_TAG}" -n "${NS}" --ignore-not-found=true
```



---

## Exercise C. A/B Benchmark: Inference Gateway vs. Round-Robin Service (8 min)

Now send **variable-length real documents** (`FiscalNote/billsum`) for **2 minutes per leg** — first through your **GKE Inference Gateway**, then directly to the **round-robin Kubernetes `ClusterIP` `Service`** (with `Connection: close` so L4 kube-proxy rotates every request blindly):

```bash
./scripts/run_ab_benchmark.sh --ns "${NS}" --user-tag "${USER_TAG}" --duration 120 --workers 32 --interval 0.05
```

Inspect **GKE Inference Gateway Workshop (a3-mega)** in Cloud Monitoring:
* **`INFERENCE-GATEWAY` window:** smooth, balanced `vllm:kv_cache_usage_perc` across your 4 pods, fewer waiting requests, tighter P95/P99.
* **`ROUND-ROBIN-SERVICE` window:** spiky per-pod KV-cache skew (some pods saturated while neighbors sit underutilized).

---

## Exercise D. 4-Point Troubleshooting Cheat Sheet (7 min)

Run these 4 diagnostic commands now so you know what **healthy** looks like before debugging real incidents:

```bash
# 1. Kueue admission status (verify zero pods stuck on schedulingGates)
kubectl get workloads,localqueues -n "${NS}"
kubectl get pods -n "${NS}" -o custom-columns="POD:.metadata.name,PHASE:.status.phase,GATES:.spec.schedulingGates[*].name"

# 2. HTTPRoute attachment & backend resolution (both must be True!)
kubectl get httproute "${ROUTE_A_NAME}" -n "${NS}" \
  -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'

# 3. EPP live metric-scraping logs (verify EPP sees all replica pods & KV-cache metrics)
kubectl logs -n "${NS}" -l "inferencepool=${POOL_A_NAME}-epp" --tail=25

# 4. HPA external metric health (no FailedGetExternalMetric 404s)
kubectl describe hpa "${POOL_A_NAME}" -n "${NS}" | grep -A6 -E "Metrics:|Conditions:|Events:"
```

| Symptom You See | Likely Root Cause | Resolution |
| :--- | :--- | :--- |
| Pod `Pending` + `GATES: kueue.x-k8s.io/admission` | Missing/wrong `kueue.x-k8s.io/queue-name` or `ClusterQueue` full | Check `kubectl describe workload -n ${NS}` & `kubectl get lq -n ${NS}` |
| `Accepted=False (NotAllowedByListeners)` | Namespace lacks `workshop=enterprise-a3-mega` label | Ask Platform Admin to label namespace / check shared Gateway `allowedRoutes` |
| `HTTP/1.1 404 Not Found` from Gateway | Wrong `"model"` name in payload (forgot `${USER_TAG}/` prefix) | Verify `"model"` matches `X-Gateway-Model-Name` in `HTTPRoute` |
| Prefix cache hit rate near `0%` | `prefix-cache-scorer` disabled/underweighted or `--enable-prefix-caching` missing on `vLLM` | Verify both vLLM APC flag and `EndpointPickerConfig` weights |

---

## Clean Up After Workshop (or Leave Ready for Review)

```bash
./scripts/cleanup_lab1.sh --ns "${NS}" --user-tag "${USER_TAG}"
```
