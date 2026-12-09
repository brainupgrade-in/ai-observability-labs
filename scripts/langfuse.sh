#!/usr/bin/env bash
# Lab 7: Langfuse on the kind cluster.
#   scripts/langfuse.sh on         install or start Langfuse, and connect the Collector and AskDocs to it
#   scripts/langfuse.sh off        stop Langfuse (scale it to 0) to free memory. The data stays on disk.
#   scripts/langfuse.sh prompt-v2  create version 2 of the AskDocs prompt with the label "candidate"
#   scripts/langfuse.sh reset-prompt  delete all versions of the AskDocs prompt and create version 1 again
# The Makefile calls it: `make langfuse`, `make langfuse-off`, `make lab-7-solution`.
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=kind-aiobs
K="kubectl --context $CTX"
NS=langfuse
LANGFUSE_VERSION=${LANGFUSE_VERSION:?set by the Makefile}
LANGFUSE_REPO=${LANGFUSE_REPO:?set by the Makefile}
OTELCOL_VERSION=${OTELCOL_VERSION:?set by the Makefile}
OTEL_REPO=${OTEL_REPO:?set by the Makefile}

rand() { python3 -c 'import secrets,sys; print(secrets.token_hex(int(sys.argv[1])))' "$1"; }
has_secret() { $K -n "$1" get secret "$2" >/dev/null 2>&1; }
secret_value() { $K -n "$1" get secret "$2" -o "jsonpath={.data.$3}" | base64 -d; }

# Call the Langfuse public API through a temporary port-forward (a random free local port).
api_start() {
  pf_log=$(mktemp)
  $K -n $NS port-forward svc/langfuse-web :3000 >"$pf_log" 2>&1 &
  PF_PID=$!
  trap 'kill $PF_PID 2>/dev/null || true' EXIT
  for _ in $(seq 30); do
    PORT=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$pf_log" | head -1)
    [ -n "$PORT" ] && break
    sleep 1
  done
  [ -n "${PORT:-}" ] || { echo "port-forward to Langfuse failed:"; cat "$pf_log"; exit 1; }
  PK=$(secret_value $NS langfuse-init public-key)
  SK=$(secret_value $NS langfuse-init secret-key)
  # Wait until the API answers (Langfuse can still be busy after its pod is "Ready").
  for _ in $(seq 60); do
    curl -sf "http://127.0.0.1:$PORT/api/public/health" >/dev/null && return 0
    sleep 2
  done
  echo "Langfuse does not answer on /api/public/health."; exit 1
}
api() {  # api METHOD PATH [JSON]
  curl -sf -u "$PK:$SK" -X "$1" "http://127.0.0.1:$PORT$2" -H 'content-type: application/json' ${3:+-d "$3"}
}

# Version 1 of the AskDocs system prompt, with the label "production", if there is none.
create_prompt_v1() {
  api GET "/api/public/v2/prompts/askdocs-system?label=production" >/dev/null && return 0
  # Version 1 is the prompt AskDocs had built in (app/agent.py, SYSTEM_PROMPT).
  api POST /api/public/v2/prompts "$(python3 -c 'import json; print(json.dumps({
    "name": "askdocs-system", "type": "text", "labels": ["production"], "commitMessage": "v1: the built-in prompt",
    "prompt": "You are AskDocs, the help assistant for Nimbus Cloud. "
              "Always use the search_docs tool before you answer. "
              "Answer in 3 sentences or fewer, using only facts from the docs. "
              "If the docs do not have the answer, say so."}))')" >/dev/null
  echo "Langfuse: created prompt askdocs-system version 1 (label production)."
}

# Start state of Lab 7: delete every version of the AskDocs prompt, then create version 1 again.
reset_prompt() {
  api_start
  api DELETE /api/public/v2/prompts/askdocs-system >/dev/null 2>&1 || true
  create_prompt_v1
}

prompt_v2() {
  api_start
  if api GET "/api/public/v2/prompts/askdocs-system?label=candidate" >/dev/null; then
    echo "A prompt version with the label \"candidate\" exists already."
    return
  fi
  # Version 2 asks the model to name the doc it used, in square brackets. Lab 7 compares it with version 1.
  api POST /api/public/v2/prompts "$(python3 -c 'import json; print(json.dumps({
    "name": "askdocs-system", "type": "text", "labels": ["candidate"],
    "commitMessage": "v2: name the source doc in square brackets",
    "prompt": "You are AskDocs, the help assistant for Nimbus Cloud. "
              "Always use the search_docs tool before you answer. "
              "Answer in 3 sentences or fewer, using only facts from the docs. "
              "End the answer with the name of the doc you used, in square brackets, for example [billing]. "
              "If the docs do not have the answer, say so."}))')" >/dev/null
  echo "Created askdocs-system version 2 with the label \"candidate\"."
}

on() {
  $K create namespace $NS --dry-run=client -o yaml | $K apply -f - >/dev/null

  # 1. Random passwords and keys, created once and kept in Secrets (never in Git).
  has_secret $NS clickhouse-auth || $K -n $NS create secret generic clickhouse-auth --from-literal=password="$(rand 16)"
  if ! has_secret $NS s3-auth; then
    ak=$(rand 8); sk=$(rand 20)
    cfg=$(printf '{"identities":[{"name":"langfuse","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' "$ak" "$sk")
    $K -n $NS create secret generic s3-auth --from-literal=access-key="$ak" --from-literal=secret-key="$sk" --from-literal=config.json="$cfg"
  fi
  has_secret $NS langfuse-init || $K -n $NS create secret generic langfuse-init \
    --from-literal=public-key="pk-lf-$(rand 16)" --from-literal=secret-key="sk-lf-$(rand 16)"
  PK=$(secret_value $NS langfuse-init public-key)
  SK=$(secret_value $NS langfuse-init secret-key)
  # The same keys for AskDocs (prompts and scores) and for the Collector (sending spans).
  $K -n askdocs create secret generic langfuse-keys --from-literal=public-key="$PK" --from-literal=secret-key="$SK" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null
  $K -n tracing create secret generic langfuse-otlp \
    --from-literal=authorization="Basic $(printf '%s:%s' "$PK" "$SK" | base64 -w0)" \
    --dry-run=client -o yaml | $K apply -f - >/dev/null

  # 2. Our own ClickHouse and SeaweedFS pods, then Langfuse with Postgres and Valkey from its Helm chart.
  $K apply -f k8s/langfuse/clickhouse.yaml -f k8s/langfuse/seaweedfs.yaml
  $K -n $NS scale statefulset clickhouse seaweedfs --replicas=1
  $K -n $NS rollout status statefulset/clickhouse --timeout=300s
  $K -n $NS rollout status statefulset/seaweedfs --timeout=300s
  helm upgrade --install langfuse langfuse --repo "$LANGFUSE_REPO" --version "$LANGFUSE_VERSION" --repository-config /dev/null \
    --kube-context $CTX -n $NS -f k8s/langfuse/values.yaml --wait --timeout 10m

  # 3. Lab settings in Langfuse, through its API: the made-up model prices and prompt version 1.
  api_start
  for m in "small 0.000001 0.000005" "premium 0.000003 0.000015"; do
    set -- $m
    # The same made-up prices as the gateway (k8s/base/20-litellm.yaml), per token.
    out=$(curl -s -u "$PK:$SK" -H 'content-type: application/json' "http://127.0.0.1:$PORT/api/public/models" \
      -d "{\"modelName\":\"$1\",\"matchPattern\":\"(?i)^$1\$\",\"unit\":\"TOKENS\",\"inputPrice\":$2,\"outputPrice\":$3}")
    case "$out" in
      *'"id"'*) echo "Langfuse: added the price of model \"$1\"." ;;
      *"already exists"*) ;;
      *) echo "Langfuse: could not add model \"$1\": $out"; exit 1 ;;
    esac
  done
  create_prompt_v1
  kill $PF_PID 2>/dev/null || true

  # 4. The Collector sends a copy of every span to Langfuse (k8s/langfuse/collector-values.yaml).
  helm upgrade --install otel-collector opentelemetry-collector --repo "$OTEL_REPO" --version "$OTELCOL_VERSION" --repository-config /dev/null \
    --kube-context $CTX -n tracing -f k8s/tracing/collector-values.yaml -f k8s/langfuse/collector-values.yaml --wait --timeout 5m

  # 5. AskDocs: turn on prompts from Langfuse and scores (app/langfuse_api.py).
  $K -n askdocs set env deploy/askdocs LANGFUSE_HOST=http://langfuse-web.langfuse.svc:3000
  $K -n askdocs rollout status deploy/askdocs --timeout=300s
}

off() {
  $K get namespace $NS >/dev/null 2>&1 || return 0
  $K -n askdocs set env deploy/askdocs LANGFUSE_HOST= >/dev/null 2>&1 || true
  $K -n $NS scale deployment --all --replicas=0
  $K -n $NS scale statefulset --all --replicas=0
  # Remove the Langfuse pipeline from the Collector: back to the Lab 6 settings.
  if helm status otel-collector --kube-context $CTX -n tracing >/dev/null 2>&1; then
    helm upgrade otel-collector opentelemetry-collector --repo "$OTEL_REPO" --version "$OTELCOL_VERSION" --repository-config /dev/null \
      --kube-context $CTX -n tracing -f k8s/tracing/collector-values.yaml --wait --timeout 5m >/dev/null
  fi
  echo "Langfuse is stopped (scaled to 0). Its data stays on disk. Start it again with: make langfuse"
}

case "${1:-}" in
  on) on ;;
  off) off ;;
  prompt-v2) prompt_v2 ;;
  reset-prompt) reset_prompt ;;
  *) echo "usage: $0 on|off|prompt-v2|reset-prompt"; exit 1 ;;
esac
