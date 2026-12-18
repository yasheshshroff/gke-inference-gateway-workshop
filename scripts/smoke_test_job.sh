#!/usr/bin/env bash
# =============================================================================
# smoke_test_job.sh — Job-based multi-model smoke test (NO kubectl exec needed!)
# Runs a short-lived batch/v1 Job inside the VPC to query the internal Gateway
# (gke-l7-rilb) for both Model A and Model B (plus an intentional 404 check),
# honoring enterprise least-privilege policies where attendees do NOT exec into pods.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DRY_RUN_DIR=""
MODEL_OVERRIDE=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --ns <namespace>       Target namespace (default: \$NS or user-01)
  --user-tag <tag>       Unique attendee tag for shared-namespace runs (default: \$NS)
  --model <served-name>  Test only one specific served model name
  --dry-run <dir>        Render Job YAML to <dir> without applying
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ns)       export NS="$2"; shift 2 ;;
    --user-tag) export USER_TAG="$2"; shift 2 ;;
    --model)    MODEL_OVERRIDE="$2"; shift 2 ;;
    --dry-run)  DRY_RUN_DIR="$2"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *)          echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

JOB_NAME="smoke-test-${USER_TAG}"
KUEUE_JOB_LABELS="$(kueue_labels_yaml "${KUEUE_CPU_QUEUE}" "    ")"

if [[ -n "${DRY_RUN_DIR}" ]]; then
  GW_IP="10.0.0.10"
else
  GW_IP="$(kubectl get "gateway/${GATEWAY_NAME}" -n "${EFFECTIVE_GATEWAY_NS}" -o jsonpath='{.status.addresses[0].value}')"
  if [[ -z "${GW_IP}" ]]; then
    echo "ERROR: Gateway '${EFFECTIVE_GATEWAY_NS}/${GATEWAY_NAME}' has no IP assigned yet." >&2
    exit 1
  fi
fi

if [[ -n "${MODEL_OVERRIDE}" ]]; then
  MODELS_LIST="${MODEL_OVERRIDE}"
else
  MODELS_LIST="${SERVED_MODEL_A},${SERVED_MODEL_B}"
fi

OUT_DIR="${DRY_RUN_DIR:-$(mktemp -d)}"
mkdir -p "${OUT_DIR}"
if [[ -z "${DRY_RUN_DIR}" ]]; then
  trap 'rm -rf "${OUT_DIR}"' EXIT
fi

cat > "${OUT_DIR}/smoke_test_job.yaml" <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB_NAME}
  namespace: ${NS}
  labels:
    app: ${JOB_NAME}
    workshop-user: ${USER_TAG}
${KUEUE_JOB_LABELS}
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 300
  template:
    metadata:
      labels:
        app: ${JOB_NAME}
        workshop-user: ${USER_TAG}
    spec:
      restartPolicy: Never
      containers:
        - name: smoke-test
          image: ${PYTHON_IMAGE}
          env:
            - name: GW_URL
              value: "http://${GW_IP}:${GATEWAY_PORT}/v1/chat/completions"
            - name: MODELS_CSV
              value: "${MODELS_LIST}"
          command:
            - python3
            - -c
            - |
              import json, os, sys, time, urllib.error, urllib.request

              gw_url = os.environ["GW_URL"]
              models = [m.strip() for m in os.environ["MODELS_CSV"].split(",") if m.strip()]
              failed = False

              def query(model_name, prompt):
                  payload = json.dumps({
                      "model": model_name,
                      "messages": [{"role": "user", "content": prompt}],
                      "max_tokens": 80,
                      "temperature": 0.2,
                  }).encode("utf-8")
                  req = urllib.request.Request(
                      gw_url, data=payload,
                      headers={"Content-Type": "application/json", "Connection": "close"},
                      method="POST",
                  )
                  t0 = time.perf_counter()
                  try:
                      with urllib.request.urlopen(req, timeout=60) as resp:
                          body = json.loads(resp.read().decode("utf-8"))
                          return resp.status, time.perf_counter() - t0, body
                  except urllib.error.HTTPError as e:
                      return e.code, time.perf_counter() - t0, e.read().decode("utf-8", errors="replace")

              for m in models:
                  print(f"\n=== Testing model: {m} via {gw_url} ===", flush=True)
                  code, dt, body = query(m, "In one concise sentence, explain why KV-cache routing helps LLM inference.")
                  if code == 200 and isinstance(body, dict):
                      reply = body["choices"][0]["message"]["content"].strip()
                      returned_model = body.get("model", "<missing>")
                      print(f"[PASS] HTTP 200 in {dt:.2f}s | model={returned_model}\n  Reply: {reply}", flush=True)
                  else:
                      print(f"[FAIL] HTTP {code} in {dt:.2f}s | body={body}", flush=True)
                      failed = True

              print("\n=== Testing unknown model (expects HTTP 404 from Gateway) ===", flush=True)
              code, dt, _ = query("nonexistent/unregistered-model", "hello")
              if code == 404:
                  print(f"[PASS] Unregistered model cleanly rejected with HTTP 404 in {dt:.2f}s", flush=True)
              else:
                  print(f"[WARN] Expected HTTP 404 for unknown model, got HTTP {code}", flush=True)

              sys.exit(1 if failed else 0)
          resources:
            requests:
              cpu: "250m"
              memory: "256Mi"
            limits:
              cpu: "500m"
              memory: "512Mi"
EOF

if [[ -n "${DRY_RUN_DIR}" ]]; then
  echo "Dry-run complete. Rendered: ${DRY_RUN_DIR}/smoke_test_job.yaml"
  exit 0
fi

kubectl delete job "${JOB_NAME}" -n "${NS}" --ignore-not-found=true >/dev/null
kubectl apply -f "${OUT_DIR}/smoke_test_job.yaml"
echo "Waiting for ${JOB_NAME} in namespace ${NS} (no pods/exec required)..."
if kubectl wait --for=condition=complete "job/${JOB_NAME}" -n "${NS}" --timeout=180s >/dev/null 2>&1; then
  kubectl logs "job/${JOB_NAME}" -n "${NS}"
else
  echo "Job ${JOB_NAME} did not complete cleanly. Logs / status:"
  kubectl logs "job/${JOB_NAME}" -n "${NS}" 2>/dev/null || true
  kubectl describe "job/${JOB_NAME}" -n "${NS}" | tail -n 20
  exit 1
fi
