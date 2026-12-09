#!/usr/bin/env bash
# The capstone drill (Lab 10): "The AI bill doubled overnight".
#
# Do not read this file before you have written your root-cause note. It gives the answer away.
#
#   ./scripts/drill.sh start   the night: something changes in the cluster (used by `make drill`)
#   ./scripts/drill.sh stop    undo it (used by `make lab-10` and `make lab-10-solution`)
#   ./scripts/drill.sh spend   print the spend per hour and the token numbers now (used by `make spend`)
set -euo pipefail

K="kubectl --context kind-aiobs"
NS=askdocs

# A release of AskDocs: new settings, then a rolling restart of the pod.
# Release 1.1.0 turns on follow-up questions (each user's last 4 questions are sent again with every model call)
# and lowers the made-up docs index timeouts from 10% to 2%. Release 1.0.0 is the normal app.
release() {
  local version=$1 turns=$2 error_rate=$3
  $K -n $NS set env deploy/askdocs FOLLOW_UP_TURNS="$turns" TOOL_ERROR_RATE="$error_rate" \
    OTEL_RESOURCE_ATTRIBUTES="service.version=$version" >/dev/null
  # The text that `kubectl rollout history deploy/askdocs` shows for this change. Set it after the change:
  # Kubernetes copies it to the new revision (set before, it would rename the revision that is running now).
  $K -n $NS annotate deploy/askdocs kubernetes.io/change-cause="release $version" --overwrite >/dev/null
  $K -n $NS rollout status deploy/askdocs --timeout=300s >/dev/null
}

# One PromQL query through the Kubernetes API (no port-forward needed). Prints the first value, or "-".
P='/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy'
q() {
  $K get --raw "$P/api/v1/query?query=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$1")" |
    python3 -c 'import json,sys; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "-")'
}

case "${1:-}" in
  start)
    release 1.1.0 4 0.02
    echo "The night starts now ($(date +%H:%M)). Keep the load on."
    echo "Wait 20 minutes. Then it is 'the next morning': open labs/lab-10.md, Part 2."
    ;;
  stop)
    release 1.0.0 0 0.1
    echo "AskDocs runs release 1.0.0 ($(date +%H:%M))."
    ;;
  spend)
    calls='increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m])'
    printf 'Spend per hour, pace of the last 10 minutes:  $%.3f\n' "$(q 'sum(rate(litellm_spend_metric_total[10m])) * 3600')"
    printf 'Input tokens per model call, last 10 minutes: %.0f\n' \
      "$(q "sum(increase(litellm_input_tokens_metric_total[10m])) / sum($calls)")"
    printf 'Model calls per question, last 10 minutes:    %.2f\n' \
      "$(q 'sum(rate(askdocs_model_calls_total[10m])) / sum(rate(askdocs_requests_total{status="ok"}[10m]))')"
    ;;
  *)
    echo "usage: $0 start|stop|spend" >&2
    exit 1
    ;;
esac
