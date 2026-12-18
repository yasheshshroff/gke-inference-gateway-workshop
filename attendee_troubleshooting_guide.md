# Enterprise GKE Inference Workshop — Attendee Troubleshooting Cheat Sheet

> **Golden Rule for Any Stuck Resource (Two-Gate Check):**
> 1. **Gate 1 (Kueue Admission):** Did Kueue admit the Deployment/Job? (`kubectl get workloads -n "${NS}"`)
> 2. **Gate 2 (Kubernetes Scheduling & Runtime):** Did the Pod schedule and start cleanly? (`kubectl describe pod <POD> -n "${NS}" | tail -n 20`)
>
> **Console Path for Any Stuck Workload:**
> **Kubernetes Engine → Workloads** → filter **Namespace = `${NS}`** → click the Deployment or Job → **Managed pods** → click the `Unschedulable`/`Pending`/`Error`/`Evicted` pod → **`Events`** and **`Logs`** tabs.

---

## Quick "What's Wrong in My Namespace?" One-Liners

```bash
# 1. All pods and their current phase / node placement
kubectl get pods -n "${NS}" -o wide

# 2. All recent Warning events in your namespace (fastest root-cause view!)
kubectl get events -n "${NS}" --field-selector type=Warning --sort-by='.lastTimestamp'

# 3. Kueue admission status for every Deployment & Job in your namespace
kubectl get localqueues,workloads -n "${NS}"
```

---

## Lab 1 — Task 0: Environment, Namespace & Hugging Face Secret

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **Wrong kubeconfig / context** | `namespaces "user-01" not found` or `Unauthorized` | `kubectl config current-context` <br> `kubectl get ns "${NS}"` | Re-run `gcloud container clusters get-credentials "${CLUSTER_NAME}" --location="${CLUSTER_LOCATION}" --project="${PROJECT_ID}"` and `source ./config.env`. |
| **Missing `hf-secret` or bad `HF_TOKEN`** | `CreateContainerConfigError` (`secret "hf-secret" not found`) or vLLM crashes with `401 Unauthorized` / `403 Forbidden (gated repo)` | `kubectl get secret hf-secret -n "${NS}"` <br> `kubectl logs -n "${NS}" -l "app=${POOL_A_NAME}" --tail=30` | Accept the model license on Hugging Face (`google/gemma-4-E2B-it`), then re-apply `hf-secret` with a valid Read token and restart the Deployment: `kubectl rollout restart deploy/${POOL_A_NAME} -n "${NS}"`. |
| **Missing namespace label (`workshop=enterprise-a3-mega`)** | Later causes `HTTPRoute` `NotAllowedByListeners` | `kubectl get ns "${NS}" --show-labels` | Ask the workshop facilitator / Platform Admin to label your namespace `workshop=enterprise-a3-mega`. |
| **GPU `ResourceQuota` exceeded** | `exceeded quota: gpu-quota` in ReplicaSet events | `kubectl describe resourcequota gpu-quota -n "${NS}"` | Verify `validate_gpu_budget` shows peak GPUs `<= 8` and check for leftover pods (`kubectl get pods -n "${NS}"`). |

---

## Lab 1 — Task 1: Deploy Multi-Replica Model A (`vLLM` + `Service` + `HPA`)

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **Blocked by Kueue (`schedulingGates`)** | Pods stay `Pending` with `GATES: kueue.x-k8s.io/admission` | `kubectl get pods -n "${NS}" -o custom-columns="POD:.metadata.name,PHASE:.status.phase,GATES:.spec.schedulingGates[*].name"` <br> `kubectl describe workload -n "${NS}" \| tail -n 20` | Verify `kueue.x-k8s.io/queue-name: ${KUEUE_LOCAL_QUEUE}` matches `kubectl get localqueues -n "${NS}"` and `Active=True`. |
| **Insufficient GPU / CPU / Node taint** | Kueue shows `ADMITTED=True`, but pod stays `Pending` (`FailedScheduling`) | `kubectl describe pod -l "app=${POOL_A_NAME}" -n "${NS}" \| grep -A 10 "^Events:"` | Check if another replica or old pod is still holding GPUs (`kubectl describe resourcequota gpu-quota -n "${NS}"`). |
| **Pod `Evicted` during model download** | Pods cycle `Running → Error → Evicted` every ~60s | `kubectl describe pod <EVICTED_POD> -n "${NS}" \| grep -A 4 -E "Reason:|Message:"` | `Pod ephemeral local storage usage exceeds the total limit` — raise `limits.ephemeral-storage` (`30Gi` for `fast`, `100Gi` for `enterprise-prod`, `200Gi` for `large-tp`). |
| **Slow startup / `ImagePullBackOff` / HF `429`** | Pod stays `0/1 Running` or `ImagePullBackOff` beyond 5 min | `kubectl describe pod -l "app=${POOL_A_NAME}" -n "${NS}" \| tail -n 20` <br> `kubectl logs -n "${NS}" -l "app=${POOL_A_NAME}" --tail=40` | Startup probe allows up to 30 min (`360 × 5s`); watch container logs for safetensors download progress. If Docker Hub / HF `429`, wait 60s or switch to your Enterprise Artifact Registry mirrored `VLLM_IMAGE`. |
| **Gradio UI unreachable** *(optional)* | Browser cannot connect to `localhost:8080` | `kubectl get pods,svc -n "${NS}" -l app=gradio` | Ensure `kubectl port-forward -n "${NS}" svc/gradio 8080:8080` is running in a separate terminal tab (or use Cloud Shell Web Preview on port 8080). |

---

## Lab 1 — Task 2: Deploy Inference Gateway Extensions (`bbr`, `InferencePool` + EPP, `InferenceObjective`)

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **Shared `bbr` unhealthy** | Later causes `HTTP 404` on all `/v1/chat/completions` calls | `kubectl get pods -n "${EFFECTIVE_GATEWAY_NS}" -l app=body-based-router` | Confirm `1/1 Running`. In `GATEWAY_MODE=shared`, alert the facilitator if `bbr` is down (do **not** install a second `bbr` in `${NS}`). |
| **`helm upgrade --install` fails** | `CRD not found` or `forbidden` RBAC error | `helm list -n "${NS}"` <br> `kubectl get inferencepool,inferenceobjective -n "${NS}"` | Confirm `GAIE_VERSION=v1.3.1` and `--namespace "${NS}"`. If RBAC error, notify the facilitator. |
| **EPP pod not Ready / `0/1` confusion** | EPP shows `0/1 Running` or `CrashLoopBackOff` | `kubectl get pods -n "${NS}" -l "inferencepool=${POOL_A_NAME}-epp"` <br> `kubectl logs -n "${NS}" -l "inferencepool=${POOL_A_NAME}-epp" --tail=30` | If `EPP_REPLICAS=1`, the single pod must be `1/1 Running`. *(If `EPP_REPLICAS=3`, leader election keeps **1** active `1/1` leader and **2** `0/1` standbys — that is normal!)* Check `autopilot: false` in `/tmp/epp-values-${NS}.yaml`. |
| **EPP not scraping vLLM `/metrics`** | EPP logs show scrape errors or empty metrics | `kubectl logs -n "${NS}" -l "app=${POOL_A_NAME}" --tail=20 \| grep "/metrics"` | Healthy vLLM logs show `GET /metrics HTTP/1.1 200 OK` from the EPP pod IP. Verify `matchLabels.app=${POOL_A_NAME}` matches your vLLM Deployment pod labels. |

---

## Lab 1 — Task 3: Attach `HTTPRoute` to Shared Internal Gateway & Smoke Test

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **`HTTPRoute` `Accepted=False (NotAllowedByListeners)`** | Route never becomes Ready; Gateway returns `404` | `kubectl get httproute "${ROUTE_A_NAME}" -n "${NS}" -o jsonpath='{range .status.parents[0].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'` | Verify `parentRefs.namespace` is `${EFFECTIVE_GATEWAY_NS}` (`inference-gateway`) and your namespace has label `workshop=enterprise-a3-mega`. |
| **`HTTPRoute` `ResolvedRefs=False (BackendNotFound)`** | Route accepted, but backend unresolved | `kubectl get inferencepool "${POOL_A_NAME}" -n "${NS}"` | Ensure `backendRefs` uses `group: inference.networking.k8s.io`, `kind: InferencePool`, and exact `${POOL_A_NAME}` from Task 2. |
| **`smoke_test_job.sh` times out (`Unschedulable` / `Pending` Job pod)** | Job shows `Admitted by clusterQueue...` + `Created pod:...`, then hangs; Console shows **`! Unschedulable`** | `kubectl describe job "smoke-test-${USER_TAG}" -n "${NS}" \| tail -n 15` <br> `kubectl describe pod -l "app=smoke-test-${USER_TAG}" -n "${NS}" \| grep -A 10 "^Events:"` | **If `Job suspended` (no pod created):** set `export KUEUE_CPU_QUEUE=workshop-cpu-lq` (not GPU queue). **If `FailedScheduling: Insufficient cpu`:** free CPU by scaling standby EPP replicas to `1` (and removing optional `gradio` if unused), then re-run: <br> `kubectl scale deploy "${POOL_A_NAME}-epp" "${POOL_B_NAME}-epp" -n "${NS}" --replicas=1` <br> `./scripts/smoke_test_job.sh --ns "${NS}" --user-tag "${USER_TAG}"` *(or add `--model "${USER_TAG}/<new-model>"` after a live model switch)* |
| **`HTTP 404 Not Found` from Gateway** | Smoke test gets `404` for Model A | `kubectl get httproute "${ROUTE_A_NAME}" -n "${NS}" -o yaml \| grep -A 8 matches` | Confirm JSON `"model"` matches `${SERVED_MODEL_A}` (`user-01/google/gemma-4-E2B-it`, including `${USER_TAG}/` prefix!) and `headers:` + `path:` are **AND-ed** in one `matches` list item (no `-` before `path:`). |
| **`HTTP 503` / `429` right after route creation** | Transient error on first call | `kubectl get gateway "${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}"` | Regional Envoy LB backend programming takes 30–90s after `HTTPRoute` is `Accepted=True`; wait 30s and re-run `./scripts/smoke_test_job.sh`. |

---

## Lab 1 — Task 4 & Task 4.5: Multi-Model Routing (Pool B) & Live Model Switching (`switch_model.sh`)

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **Model B routes to Model A (or `404`)** | Wrong model replies or `404` for Model B | `kubectl get httproute -n "${NS}"` <br> `kubectl get httproute "${ROUTE_B_NAME}" -n "${NS}" -o yaml \| grep -A 8 matches` | Confirm both `route-pool-a-*` and `route-pool-b-*` have **AND-ed** `headers` + `path` (an extra `- ` before `path:` turns it into an OR rule that hijacks all traffic!). |
| **`switch_model.sh` rejected by policy or quota** | `blocked by enterprise model-origin policy` or `Combined peak GPUs exceeds quota (8)` | `kubectl get hpa,deploy -n "${NS}"` | Use an approved model (`gemma-4-*`, `Llama-3.3-*`, `NVIDIA-Nemotron-*`). Lower `--max` / `--tp` or scale down the other pool first so `Pool A peak + Pool B peak <= 8`. |
| **`switch_model.sh` rollout loops (`0 of 2 updated replicas available`)** | Rollout repeats endlessly without finishing | `kubectl get pods -n "${NS}" -l "app=${POOL_B_NAME}"` <br> `kubectl describe pod <FAILING_POD> -n "${NS}" \| tail -n 20` | Check for **`Evicted` (`ephemeral-storage`)** (pass `--ephemeral-storage 100Gi` or `200Gi` for 70B) or **`OOMKilled` / CUDA OOM** (increase `--tp 2` for 31B+ dense models or lower `--max-len`). |
| **Smoke test fails after model switch** | `HTTP 404` using old model name | `kubectl get httproute "${ROUTE_B_NAME}" -n "${NS}" -o jsonpath='{.spec.rules[0].matches[0].headers[0].value}'; echo ""` | Pass the **new** served model name to `--model`, e.g. `./scripts/smoke_test_job.sh --ns "${NS}" --user-tag "${USER_TAG}" --model "${USER_TAG}/google/gemma-4-26B-A4B-it"`. |

---

## Lab 2 — Exercise A: Baseline `vllm bench serve` & Live HPA (`2 → 4 → 2`)

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **HPA shows `<unknown>/10m` or `FailedGetExternalMetric`** | HPA never scales past `2` replicas | `kubectl describe hpa "${POOL_A_NAME}" -n "${NS}" \| grep -A 10 -E "Metrics:\|Conditions:\|Events:"` <br> `kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/${NS}/prometheus.googleapis.com\|inference_pool_average_kv_cache_utilization\|gauge"` | Wait ~2 min after load starts for GMP to scrape and publish. Verify `gmp-system-collector-secret-read` RoleBinding exists in `${NS}` (`kubectl get rolebinding -n "${NS}"`). |
| **HPA wants 4 replicas, but pods 3 & 4 stay `Pending`** | `REPLICAS: 4` on HPA, only 2 pods `Running` | `kubectl get workloads,pods -n "${NS}"` <br> `kubectl describe resourcequota gpu-quota -n "${NS}"` | Confirm Pool B isn't holding `>4` GPUs (`4 + 2 = 6 <= 8`). Check `kubectl describe workload` for Kueue quota availability. |
| **`benchmark` Job stuck `Suspended` or `Pending`** | No logs from `kubectl logs -f job/benchmark-${USER_TAG}` | `kubectl describe job "benchmark-${USER_TAG}" -n "${NS}" \| tail -n 15` <br> `kubectl describe pod -l "app=benchmark-${USER_TAG}" -n "${NS}" \| grep -A 10 "^Events:"` | Ensure `KUEUE_CPU_QUEUE` is set to your CPU queue (`workshop-cpu-lq`) and CPU nodes have `2` vCPU / `6Gi` RAM free. |
| **Dashboards appear blank** | Empty charts in Cloud Monitoring | Check Console URL & top filter | Set time window to **Last 15 minutes**, enable **30s auto-refresh**, and set the **`namespace`** filter to your `${NS}`. |

---

## Lab 2 — Exercise B: EPP `prefix-cache-scorer` Experiment (`misconfigured` vs. `cache-optimized`)

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **`toggle_epp_weights.sh` rejects mode or fails Helm upgrade** | `Invalid --mode` or `Error: UPGRADE FAILED` | `kubectl get pods -n "${NS}" -l "inferencepool=${POOL_A_NAME}-epp"` <br> `kubectl get cm "${POOL_A_NAME}-epp" -n "${NS}" -o yaml` | Valid modes are **`misconfigured`**, **`balanced`**, and **`cache-optimized`** (not `optimized`). Verify `prefix-cache-scorer` weight in the ConfigMap after rollout. |
| **Prefix cache hit ratio stays ~`0%` in `cache-optimized`** | No TTFT improvement between runs | `kubectl get deploy "${POOL_A_NAME}" -n "${NS}" -o yaml \| grep -E "enable-prefix-caching\|--model"` <br> `kubectl get cm "${POOL_A_NAME}-epp" -n "${NS}" -o yaml \| grep -A 6 prefix-cache-scorer` | Confirm **both** `--enable-prefix-caching` on the vLLM Deployment **and** `prefix-cache-scorer` (`weight: 5`) in the EPP ConfigMap are active, and that Pool A has `4` Running replicas. |
| **Payloads silently bypass BBR / prefix routing** | Requests fail or don't match custom prefix | Check prompt size | Remember BBR enforces a **250 KB request-body streaming cap** (our lab's ~3k-token prefixes are ~15 KB, safely under 250 KB). |

---

## Lab 2 — Exercise C & Cleanup: `billsum` A/B Benchmark & Namespace Teardown

| Potential Issue | Symptom | Terminal Check | Fast Fix |
| :--- | :--- | :--- | :--- |
| **`run_ab_benchmark.sh` fails to fetch `FiscalNote/billsum`** | Python `URLError` / timeout in Job logs | `kubectl logs -n "${NS}" -l "app=ab-bench-${USER_TAG}" --tail=30` | Cluster egress to `datasets-server.huggingface.co` may be blocked/throttled; use Exercise B's offline synthetic Enterprise knowledge prefixes (`vllm bench serve`) instead. |
| **Leftover GPUs held after workshop** | Quota still shows GPUs in use after `cleanup_lab1.sh` | `kubectl get pods,deploy,hpa,inferencepool,httproute,jobs -n "${NS}"` <br> `kubectl describe resourcequota gpu-quota -n "${NS}"` | Re-run `./scripts/cleanup_lab1.sh --ns "${NS}" --user-tag "${USER_TAG}"` (safely deletes your namespace resources while leaving the shared `Gateway` & `bbr` untouched). |
