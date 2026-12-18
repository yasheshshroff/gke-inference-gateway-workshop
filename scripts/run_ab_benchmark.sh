#!/usr/bin/env bash
# =============================================================================
# run_ab_benchmark.sh — Compact A/B comparison (2 min each, in-cluster)
# Compares KV-Cache/Prefix-Aware GKE Inference Gateway (gke-l7-rilb) vs.
# Standard Round-Robin Kubernetes ClusterIP Service using variable-length
# prompts from FiscalNote/billsum (upgraded from Google Doc Tasks 6-7 to fit
# inside a 45-min workshop with ZERO external load balancers).
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DURATION_SEC=120
WORKERS=32
INTERVAL_SEC=0.05
TARGET="both"   # gateway | service | both
DRY_RUN_DIR=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --ns <namespace>       Attendee namespace (default: \$NS or user-01)
  --user-tag <tag>       Unique attendee tag for shared-NS runs (default: \$NS)
  --duration <seconds>   Seconds per leg (default: 120 = 2 min each)
  --workers <int>        Concurrent client threads (default: 32)
  --interval <seconds>   Target inter-arrival seconds (default: 0.05 = 20 QPS)
  --target <mode>        gateway | service | both (default: both)
  --dry-run <dir>        Render Job YAML to <dir> without applying
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ns)        export NS="$2"; shift 2 ;;
    --user-tag)  export USER_TAG="$2"; shift 2 ;;
    --duration)  DURATION_SEC="$2"; shift 2 ;;
    --workers)   WORKERS="$2"; shift 2 ;;
    --interval)  INTERVAL_SEC="$2"; shift 2 ;;
    --target)    TARGET="$2"; shift 2 ;;
    --dry-run)   DRY_RUN_DIR="$2"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    *)           echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

if [[ -n "${DRY_RUN_DIR}" ]]; then
  GW_IP="10.0.0.10"
else
  GW_IP="$(kubectl get "gateway/${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}')"
  if [[ -z "${GW_IP}" ]]; then
    echo "ERROR: Gateway '${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME}' has no IP yet." >&2
    exit 1
  fi
fi

KUEUE_JOB_LABELS="$(kueue_labels_yaml "${KUEUE_CPU_QUEUE}" "    ")"
SVC_HOST="${POOL_A_NAME}.${NS}.svc.cluster.local"
OUT_DIR="${DRY_RUN_DIR:-$(mktemp -d)}"
mkdir -p "${OUT_DIR}"
if [[ -z "${DRY_RUN_DIR}" ]]; then
  trap 'rm -rf "${OUT_DIR}"' EXIT
fi

cat > "${OUT_DIR}/ab_benchmark.yaml" <<EOF
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: ab-bench-script-${USER_TAG}
  namespace: ${NS}
data:
  run_ab.py: |
    import argparse, collections, concurrent.futures, json, random, statistics, time, urllib.request

    def fetch_billsum(limit=50):
        url = f"https://datasets-server.huggingface.co/rows?dataset=FiscalNote%2Fbillsum&config=default&split=train&offset=0&length={limit}"
        req = urllib.request.Request(url, headers={"User-Agent": "enterprise-workshop-bench/1.0"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        prompts = []
        for item in data.get("rows", []):
            row = item.get("row", {})
            title = (row.get("title") or "").strip()
            text = (row.get("text") or "").strip()[:3000]
            if title and text:
                prompts.append(f"Summarize the key points of bill '{title}' in 3 concise bullets:\n\n{text}")
        return prompts

    def send_one(base_url, model, prompt):
        # Connection: close ensures fresh TCP connections so ClusterIP L4 round-robin does not pin to 1 pod
        body = json.dumps({
            "model": model,
            "messages": [{"role": "user", "content": prompt}],
            "max_tokens": 128,
            "temperature": 0.2
        }).encode("utf-8")
        req = urllib.request.Request(
            f"{base_url}/v1/chat/completions",
            data=body,
            headers={"Content-Type": "application/json", "Connection": "close"},
            method="POST",
        )
        t0 = time.perf_counter()
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                resp.read()
                return (resp.status, time.perf_counter() - t0)
        except urllib.error.HTTPError as e:
            return (e.code, time.perf_counter() - t0)
        except Exception:
            return (0, time.perf_counter() - t0)

    def run_leg(label, base_url, model, prompts, duration, interval, workers):
        print(f"\n=== [{label}] {base_url} | duration={duration}s | workers={workers} | target_qps={1/interval:.1f} ===", flush=True)
        results = []
        t_start = time.perf_counter()
        next_t = t_start
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            futs = []
            while time.perf_counter() - t_start < duration:
                sleep_s = next_t - time.perf_counter()
                if sleep_s > 0:
                    time.sleep(sleep_s)
                next_t += interval
                futs.append(ex.submit(send_one, base_url, model, random.choice(prompts)))
            for f in concurrent.futures.as_completed(futs):
                results.append(f.result())
        elapsed = time.perf_counter() - t_start
        counts = collections.Counter(code for code, _ in results)
        ok_lat = sorted(lat for code, lat in results if 200 <= code < 300)
        print(f"Elapsed: {elapsed:.1f}s | Total: {len(results)} | Actual QPS: {len(results)/elapsed:.2f} | Statuses: {dict(counts)}", flush=True)
        if ok_lat:
            p50 = statistics.median(ok_lat)
            p95 = ok_lat[int(0.95 * (len(ok_lat) - 1))]
            p99 = ok_lat[int(0.99 * (len(ok_lat) - 1))]
            print(f"2xx Latency (s) -> Mean: {statistics.mean(ok_lat):.3f} | P50: {p50:.3f} | P95: {p95:.3f} | P99: {p99:.3f} | Max: {ok_lat[-1]:.3f}", flush=True)

    def main():
        p = argparse.ArgumentParser()
        p.add_argument("--model", required=True)
        p.add_argument("--gw-url", required=True)
        p.add_argument("--svc-url", required=True)
        p.add_argument("--target", choices=["gateway", "service", "both"], default="both")
        p.add_argument("--duration", type=int, default=120)
        p.add_argument("--interval", type=float, default=0.05)
        p.add_argument("--workers", type=int, default=32)
        args = p.parse_args()
        prompts = fetch_billsum(50)
        print(f"Loaded {len(prompts)} variable-length prompts from FiscalNote/billsum.", flush=True)
        if args.target in ("gateway", "both"):
            run_leg("INFERENCE-GATEWAY", args.gw_url, args.model, prompts, args.duration, args.interval, args.workers)
        if args.target in ("service", "both"):
            run_leg("ROUND-ROBIN-SERVICE", args.svc_url, args.model, prompts, args.duration, args.interval, args.workers)

    if __name__ == "__main__":
        main()
---
apiVersion: batch/v1
kind: Job
metadata:
  name: ab-benchmark-${USER_TAG}
  namespace: ${NS}
  labels:
    app: ab-benchmark-${USER_TAG}
    workshop-user: ${USER_TAG}
${KUEUE_JOB_LABELS}
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app: ab-benchmark-${USER_TAG}
        workshop-user: ${USER_TAG}
    spec:
      restartPolicy: Never
      containers:
        - name: bench
          image: ${PYTHON_IMAGE}
          command:
            - python3
            - /scripts/run_ab.py
            - --model=${SERVED_MODEL_A}
            - --gw-url=http://${GW_IP}:${GATEWAY_PORT}
            - --svc-url=http://${SVC_HOST}:8000
            - --target=${TARGET}
            - --duration=${DURATION_SEC}
            - --interval=${INTERVAL_SEC}
            - --workers=${WORKERS}
          resources:
            requests:
              cpu: "1"
              memory: "1Gi"
            limits:
              cpu: "2"
              memory: "2Gi"
          volumeMounts:
            - name: script
              mountPath: /scripts
      volumes:
        - name: script
          configMap:
            name: ab-bench-script-${USER_TAG}
EOF

if [[ -n "${DRY_RUN_DIR}" ]]; then
  echo "Dry-run complete. Rendered: ${DRY_RUN_DIR}/ab_benchmark.yaml"
  exit 0
fi

kubectl delete job "ab-benchmark-${USER_TAG}" -n "${NS}" --ignore-not-found=true
kubectl apply -f "${OUT_DIR}/ab_benchmark.yaml"
echo "Streaming A/B benchmark logs (namespace=${NS}, user=${USER_TAG})..."
kubectl wait --for=condition=Ready pod -l "app=ab-benchmark-${USER_TAG}" -n "${NS}" --timeout=120s || true
kubectl logs -f "job/ab-benchmark-${USER_TAG}" -n "${NS}"
