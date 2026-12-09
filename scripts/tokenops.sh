#!/usr/bin/env bash
# Lab 9: gateway keys for the LiteLLM gateway.
#   scripts/tokenops.sh on      install the gateway database, connect LiteLLM to it, and create the teams and keys
#   scripts/tokenops.sh reset   take the budget and the model allow-list off the status-bot key (start of Lab 9)
#   scripts/tokenops.sh list    print each key: alias, team, spend, budget, allowed models
#   scripts/tokenops.sh cap     the Lab 9 solution: allow-list ["small"] and a daily budget of $2 on the status-bot key
# The Makefile calls it: `make tokenops`, `make lab-9`, `make lab-9-solution`.
#
# The keys are made by LiteLLM and saved in the Secret gateway-keys (namespace askdocs), one entry per user, agent
# or app. The load generator and AskDocs read them from there. Nothing secret is stored in Git.
set -euo pipefail
cd "$(dirname "$0")/.."

CTX=kind-aiobs
K="kubectl --context $CTX"
NS=askdocs
MASTER_KEY=sk-lab-master-key   # the lab-only master key (k8s/base/00-namespace.yaml)

# Who gets a key:  <name in the Secret>  <key alias>  <team>
KEYS="
asha        user-asha         support
ben         user-ben          support
chen        user-chen         support
dina        user-dina         support
eli         user-eli          support
status-bot  agent-status-bot  agents
askdocs     app-askdocs       -
"

rand() { python3 -c 'import secrets; print(secrets.token_hex(16))'; }
secret_value() { $K -n $NS get secret "$1" -o "jsonpath={.data.$2}" 2>/dev/null | base64 -d 2>/dev/null || true; }

# Call the LiteLLM admin API through a temporary port-forward (a random free local port).
api_start() {
  pf_log=$(mktemp)
  $K -n $NS port-forward svc/litellm :4000 >"$pf_log" 2>&1 &
  PF_PID=$!
  trap 'kill $PF_PID 2>/dev/null || true' EXIT
  for _ in $(seq 30); do
    PORT=$(sed -n 's/^Forwarding from 127.0.0.1:\([0-9]*\).*/\1/p' "$pf_log" | head -1)
    [ -n "$PORT" ] && break
    sleep 1
  done
  [ -n "${PORT:-}" ] || { echo "port-forward to LiteLLM failed:"; cat "$pf_log"; exit 1; }
  for _ in $(seq 60); do
    curl -sf "http://127.0.0.1:$PORT/health/readiness" >/dev/null && return 0
    sleep 2
  done
  echo "LiteLLM does not answer on /health/readiness."; exit 1
}
api() {  # api METHOD PATH [JSON]
  curl -sf -X "$1" "http://127.0.0.1:$PORT$2" -H "Authorization: Bearer $MASTER_KEY" \
    -H 'content-type: application/json' ${3:+-d "$3"}
}

database() {
  # The database password, made once and kept in the Secret litellm-db.
  if ! $K -n $NS get secret litellm-db >/dev/null 2>&1; then
    pw=$(rand)
    $K -n $NS create secret generic litellm-db --from-literal=password="$pw" \
      --from-literal=DATABASE_URL="postgresql://litellm:$pw@litellm-db:5432/litellm"
  fi
  $K apply -f k8s/tokenops/
  $K -n $NS rollout status deploy/litellm-db --timeout=300s
  # Connect LiteLLM to the database (once). LiteLLM creates its tables when it starts.
  if ! $K -n $NS get deploy/litellm -o jsonpath='{.spec.template.spec.containers[0].env[*].name}' | grep -qw DATABASE_URL; then
    $K -n $NS set env deploy/litellm --from=secret/litellm-db --keys=DATABASE_URL
  fi
  $K -n $NS rollout status deploy/litellm --timeout=600s
}

keys() {
  api_start
  for team in support agents; do
    api GET "/team/info?team_id=$team" >/dev/null 2>&1 || {
      api POST /team/new "{\"team_id\": \"$team\", \"team_alias\": \"$team\"}" >/dev/null
      echo "LiteLLM: created team $team."
    }
  done
  args=()
  while read -r name alias team; do
    [ -n "$name" ] || continue
    key=$(secret_value gateway-keys "$name")
    # Keep a key that still works. Otherwise make a new one (a key with this alias, if any, is deleted first).
    if [ -n "$key" ] && api GET "/key/info?key=$key" >/dev/null 2>&1; then
      args+=(--from-literal="$name=$key")
      continue
    fi
    api POST /key/delete "{\"key_aliases\": [\"$alias\"]}" >/dev/null 2>&1 || true
    body="{\"key_alias\": \"$alias\""
    [ "$team" != "-" ] && body+=", \"team_id\": \"$team\""
    body+=", \"metadata\": {\"owner\": \"$name\"}}"
    key=$(api POST /key/generate "$body" | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
    echo "LiteLLM: created key $alias."
    args+=(--from-literal="$name=$key")
  done <<<"$KEYS"
  $K -n $NS create secret generic gateway-keys "${args[@]}" --dry-run=client -o yaml | $K apply -f -
}

# Start of Lab 9: no budget, no allow-list and no spend on the status-bot key.
reset() {
  api_start
  api POST /key/update '{"key_alias": "agent-status-bot", "models": [], "max_budget": null, "budget_duration": null, "spend": 0}' >/dev/null
  echo "LiteLLM: agent-status-bot has no budget and no model allow-list."
}

# One line per key, from the gateway database. Spend is in US dollars, since the key was made or its budget reset.
list() {
  api_start
  api GET "/key/list?return_full_object=true&size=100" | python3 -c "
import json, sys
print('%-18s %-9s %9s %8s %-7s %s' % ('KEY ALIAS', 'TEAM', 'SPEND', 'BUDGET', 'RESETS', 'MODELS'))
for k in sorted(json.load(sys.stdin)['keys'], key=lambda k: k.get('key_alias') or ''):
    budget = '-' if k.get('max_budget') is None else '%.3f' % k['max_budget']
    print('%-18s %-9s %9.4f %8s %-7s %s' % (k.get('key_alias') or '-', k.get('team_id') or '-', k.get('spend') or 0,
          budget, k.get('budget_duration') or '-', ','.join(k.get('models') or []) or 'all'))"
}

# The Lab 9 solution: the status-bot key may use only "small", with a daily budget of $2.
cap() {
  api_start
  api POST /key/update '{"key_alias": "agent-status-bot", "models": ["small"], "max_budget": 2, "budget_duration": "1d", "spend": 0}' >/dev/null
  echo "LiteLLM: agent-status-bot may use only \"small\", with a daily budget of \$2."
}

case "${1:-}" in
  on) database; keys ;;
  reset) reset ;;
  list) list ;;
  cap) cap ;;
  *) echo "usage: $0 on|reset|list|cap"; exit 1 ;;
esac
