SHELL := /bin/bash
CLUSTER := aiobs
NS := askdocs
KCTX := --context kind-$(CLUSTER)

.PHONY: help cluster images lab-1 lab-2 lab-2-solution lab-3 lab-3-solution lab-4 lab-4-solution lab-5 lab-5-solution lab-6 lab-6-solution lab-7 lab-7-solution lab-8 lab-8-solution lab-9 lab-9-solution lab-10 lab-10-solution drill spend tokenops keys loadgen-redeploy alerting spike-on spike-off logging tracing langfuse langfuse-off dashboards askdocs-redeploy grafana status ask load-on load-off logs clean

KPS_VERSION := 94.4.0
KPS_REPO := https://prometheus-community.github.io/helm-charts
# Lab 5: Loki and Alloy.
LOKI_VERSION := 7.7.0
ALLOY_VERSION := 1.16.0
GRAFANA_REPO := https://grafana.github.io/helm-charts
# Lab 6: Tempo and the OpenTelemetry Collector. The Tempo chart moved to the grafana-community repo in 2026.
TEMPO_VERSION := 3.2.1
TEMPO_REPO := https://grafana-community.github.io/helm-charts
OTELCOL_VERSION := 0.184.3
OTEL_REPO := https://open-telemetry.github.io/opentelemetry-helm-charts
# Lab 7: Langfuse (chart 2.4.0 = Langfuse 4.94.0). ClickHouse and SeaweedFS are our own pods (k8s/langfuse/).
LANGFUSE_VERSION := 2.4.0
LANGFUSE_REPO := https://langfuse.github.io/langfuse-k8s
# Ignore your own "helm repo" list for these charts, so a broken repo in it cannot stop the install.
NO_REPOS := --repository-config /dev/null

help:
	@echo "make cluster   - check tools and create the kind cluster"
	@echo "make lab-1     - build images and deploy Ollama, LiteLLM, AskDocs and the load generator"
	@echo "make lab-2     - install Prometheus + Grafana and scrape LiteLLM and AskDocs"
	@echo "make lab-2-solution - apply the Lab 2 solution (tool and model call counters)"
	@echo "make lab-3     - start state for Lab 3 (Lab 2 solution + starter recording rules + load on)"
	@echo "make lab-3-solution - apply the Lab 3 recording rules solution"
	@echo "make lab-4     - start state for Lab 4 (Lab 3 solution + the two Grafana dashboards from Git)"
	@echo "make lab-4-solution - load the finished token economics dashboard"
	@echo "make lab-5     - start state for Lab 5 (Lab 4 solution + Loki and Alloy collecting pod logs)"
	@echo "make lab-5-solution - apply the Lab 5 solution (the error field in the tool call log line)"
	@echo "make lab-6     - start state for Lab 6 (Lab 5 solution + Tempo, the OpenTelemetry Collector, tracing on)"
	@echo "make lab-6-solution - apply the Lab 6 solution (token counts on model call spans, trace_id in log lines)"
	@echo "make lab-7     - start state for Lab 7 (Lab 6 solution + Langfuse; Loki and Alloy stopped to save memory)"
	@echo "make lab-7-solution - apply the Lab 7 solution (the cites_doc eval and prompt version 2)"
	@echo "make lab-8     - start state for Lab 8 (Lab 7 solution, Langfuse stopped, Loki and Alloy on, Alertmanager + SLO and cost rules)"
	@echo "make lab-8-solution - apply the Lab 8 solution (the CostSpike alert)"
	@echo "make lab-9     - start state for Lab 9 (Lab 8 solution + the gateway database and one gateway key per user, agent and app)"
	@echo "make lab-9-solution - apply the Lab 9 solution (status bot: new session per check, model small, daily budget \$$2)"
	@echo "make lab-10    - start state for the capstone (Lab 9 solution, load on, AskDocs release 1.0.0)"
	@echo "make lab-10-solution - end the capstone drill: AskDocs back to release 1.0.0"
	@echo "make drill     - start the capstone drill: the night (see labs/lab-10.md)"
	@echo "make spend     - print the spend per hour, input tokens per model call and model calls per question now"
	@echo "make tokenops  - install the gateway database and create the gateway keys (k8s/tokenops/, scripts/tokenops.sh)"
	@echo "make keys      - list the gateway keys: alias, team, spend, budget and allowed models"
	@echo "make loadgen-redeploy - rebuild and restart the load generator (after you change apps/loadgen/loadgen.py)"
	@echo "make spike-on  - start the cost spike (2 batch-job agents that call the expensive large model with no pause)"
	@echo "make spike-off - stop the cost spike"
	@echo "make alerting  - deploy the alert receiver and the SLO and cost rules (k8s/alerting/)"
	@echo "make logging   - install or upgrade Loki and Alloy"
	@echo "make tracing   - install or upgrade Tempo and the OpenTelemetry Collector, and turn tracing on in AskDocs"
	@echo "make langfuse  - install or start Langfuse, and connect the Collector and AskDocs to it"
	@echo "make langfuse-off - stop Langfuse to free memory (its data stays)"
	@echo "make dashboards - load the dashboards in k8s/monitoring/dashboards/ into Grafana"
	@echo "make grafana   - print the Grafana URL and login"
	@echo "make status    - show the pods"
	@echo "make ask Q='How do I change my billing plan?'  - ask AskDocs one question"
	@echo "make load-on / load-off  - start or stop the simulated users"
	@echo "make clean     - delete the cluster"

cluster:
	./scripts/setup.sh

images:
	docker build -t askdocs:lab apps/askdocs
	docker build -t loadgen:lab apps/loadgen
	kind load docker-image askdocs:lab loadgen:lab --name $(CLUSTER)

lab-1: images langfuse-off
	kubectl $(KCTX) apply -f k8s/base/
	@# Pick up new images and config when lab-1 runs again on an existing cluster.
	kubectl $(KCTX) -n $(NS) rollout restart deploy/litellm deploy/askdocs deploy/loadgen
	@echo "Waiting for the model to download (first time: 2-5 minutes)..."
	kubectl $(KCTX) -n $(NS) rollout status deploy/ollama --timeout=600s
	kubectl $(KCTX) -n $(NS) rollout status deploy/litellm --timeout=300s
	kubectl $(KCTX) -n $(NS) rollout status deploy/askdocs --timeout=300s
	@echo "Ready. Try: make ask Q='Which regions do you support?'"

lab-2: lab-1
	helm upgrade --install monitoring kube-prometheus-stack --repo $(KPS_REPO) --version $(KPS_VERSION) \
	  --kube-context kind-$(CLUSTER) -n monitoring --create-namespace -f k8s/monitoring/values.yaml --wait --timeout 10m
	kubectl $(KCTX) apply -f k8s/monitoring/servicemonitors.yaml
	@$(MAKE) -s grafana

# Copy the Lab 2 solution into the app, rebuild and redeploy it.
lab-2-solution:
	cp labs/solutions/lab-02/metrics.py labs/solutions/lab-02/main.py apps/askdocs/app/
	@$(MAKE) -s askdocs-redeploy

lab-3: lab-2 lab-2-solution
	kubectl $(KCTX) apply -f k8s/monitoring/recording-rules.yaml
	kubectl $(KCTX) -n $(NS) scale deploy/loadgen --replicas=1
	@echo "Lab 3 ready. Let the load run for 10 minutes before the PromQL tasks."

lab-3-solution:
	kubectl $(KCTX) apply -f labs/solutions/lab-03/recording-rules.yaml

lab-4: lab-3 lab-3-solution dashboards
	@echo "Lab 4 ready. Open http://localhost:3000 > Dashboards > AI Observability."

lab-4-solution:
	kubectl $(KCTX) apply -k labs/solutions/lab-04/

lab-5: lab-4 lab-4-solution logging
	@echo "Lab 5 ready. Open http://localhost:3000 > Explore and pick the Loki data source."

# Copy the Lab 5 solution into the app, rebuild and redeploy it.
lab-5-solution:
	cp labs/solutions/lab-05/tools.py apps/askdocs/app/
	@$(MAKE) -s askdocs-redeploy

lab-6: lab-5 lab-5-solution tracing
	@echo "Lab 6 ready. Open http://localhost:3000 > Explore and pick the Tempo data source."

# Copy the Lab 6 solution into the app, rebuild and redeploy it.
lab-6-solution:
	cp labs/solutions/lab-06/agent.py labs/solutions/lab-06/logs.py apps/askdocs/app/
	@$(MAKE) -s askdocs-redeploy

# Lab 7 stops Loki and Alloy to make room for Langfuse (Lab 7 does not use logs). `make logging` starts them again.
lab-7: lab-6 lab-6-solution langfuse
	kubectl $(KCTX) -n logging scale deployment,statefulset --all --replicas=0
	$(LANGFUSE_ENV) ./scripts/langfuse.sh reset-prompt
	@echo "Lab 7 ready. Run: kubectl -n langfuse port-forward svc/langfuse-web 3001:3000"
	@echo "Then open http://localhost:3001 (admin@example.com / lab-admin)."

# Copy the Lab 7 solution into the app, redeploy it, and create prompt version 2 in Langfuse.
lab-7-solution:
	cp labs/solutions/lab-07/evals.py apps/askdocs/app/
	@$(MAKE) -s askdocs-redeploy
	$(LANGFUSE_ENV) ./scripts/langfuse.sh prompt-v2

# Lab 8 needs no Langfuse (it frees about 1.7 GB) but uses the logs again, so Loki and Alloy start again.
# Alertmanager itself is on from Lab 2 onward (k8s/monitoring/values.yaml); Lab 8 adds what uses it.
# (A sub-make: "langfuse-off" and "logging" already ran earlier in the lab-7 chain, so make would skip them.)
lab-8: lab-7 lab-7-solution
	$(MAKE) langfuse-off logging alerting
	@echo "Lab 8 ready. Run: kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093"
	@echo "Then open http://localhost:9093. Alerts arrive in: kubectl -n monitoring logs deploy/alert-receiver -f"

lab-8-solution:
	kubectl $(KCTX) apply -f labs/solutions/lab-08/cost-rules.yaml

# Lab 9 adds the gateway database and the keys, then sets the start state: the status-bot key has no budget and no
# model allow-list, the bot uses "premium", and AskDocs and the load generator restart (fresh chat history, keys read).
lab-9: lab-8 lab-8-solution spike-off tokenops
	./scripts/tokenops.sh reset
	kubectl $(KCTX) -n $(NS) set env deploy/loadgen STATUS_BOT_MODEL=premium
	kubectl $(KCTX) -n $(NS) rollout restart deploy/askdocs deploy/loadgen
	kubectl $(KCTX) -n $(NS) rollout status deploy/askdocs --timeout=300s
	kubectl $(KCTX) -n $(NS) rollout status deploy/loadgen --timeout=120s
	@echo "Lab 9 ready. Run: kubectl -n askdocs port-forward svc/litellm 4400:4000"
	@echo "The gateway API is then on http://localhost:4400 (master key: sk-lab-master-key)."

# The Lab 9 solution: the fixed status bot (a new session per check) on the model "small",
# and the status-bot key capped: only "small", $2 per day.
lab-9-solution:
	cp labs/solutions/lab-09/loadgen.py apps/loadgen/
	kubectl $(KCTX) -n $(NS) set env deploy/loadgen STATUS_BOT_MODEL=small
	@$(MAKE) -s loadgen-redeploy
	./scripts/tokenops.sh cap

# Lab 10, the capstone: the Lab 9 end state with release 1.0.0 of AskDocs and the load on.
# Langfuse stays off (memory). Metrics, logs (Loki, Alloy), traces (Tempo) and Alertmanager stay on.
lab-10: lab-9 lab-9-solution
	./scripts/drill.sh stop
	kubectl $(KCTX) -n $(NS) scale deploy/loadgen --replicas=1
	@echo "Lab 10 ready. Wait 15 minutes, then follow labs/lab-10.md."

# The capstone drill: "the night". What it changes is part of the exercise (scripts/drill.sh).
drill:
	@./scripts/drill.sh start

lab-10-solution:
	@./scripts/drill.sh stop
	@echo "Spend per hour now (it includes the last 10 minutes, so it falls over the next 10 minutes):"
	@./scripts/drill.sh spend

spend:
	@./scripts/drill.sh spend

# Gateway keys (Lab 9): a small Postgres for LiteLLM (k8s/tokenops/), then teams and one key per user, agent and app.
tokenops:
	./scripts/tokenops.sh on

keys:
	@./scripts/tokenops.sh list

# Alerts (k8s/alerting/): the alert receiver (a webhook that prints alerts), the SLO rules and the cost rules.
alerting:
	kubectl $(KCTX) apply -f k8s/alerting/
	kubectl $(KCTX) -n monitoring rollout status deploy/alert-receiver --timeout=300s

# Lab 8: the cost spike. 2 "batch-job" agents ask question after question on the expensive "large" model.
spike-on:
	kubectl $(KCTX) -n $(NS) set env deploy/loadgen SPIKE_JOBS=2
	kubectl $(KCTX) -n $(NS) scale deploy/loadgen --replicas=1
	kubectl $(KCTX) -n $(NS) rollout status deploy/loadgen --timeout=120s

spike-off:
	kubectl $(KCTX) -n $(NS) set env deploy/loadgen SPIKE_JOBS=0
	kubectl $(KCTX) -n $(NS) rollout status deploy/loadgen --timeout=120s

# Logs: Loki stores them, Alloy collects them from every pod (k8s/logging/).
logging:
	helm upgrade --install loki loki --repo $(GRAFANA_REPO) --version $(LOKI_VERSION) $(NO_REPOS) --kube-context kind-$(CLUSTER) -n logging --create-namespace \
	  -f k8s/logging/loki-values.yaml --wait --timeout 10m
	helm upgrade --install alloy alloy --repo $(GRAFANA_REPO) --version $(ALLOY_VERSION) $(NO_REPOS) --kube-context kind-$(CLUSTER) -n logging \
	  -f k8s/logging/alloy-values.yaml --wait --timeout 5m

# Traces: AskDocs sends spans to the OpenTelemetry Collector, which sends them to Tempo (k8s/tracing/).
# The last step turns tracing on in AskDocs (it is off until Lab 6) and restarts it.
tracing:
	helm upgrade --install tempo tempo --repo $(TEMPO_REPO) --version $(TEMPO_VERSION) $(NO_REPOS) --kube-context kind-$(CLUSTER) -n tracing --create-namespace \
	  -f k8s/tracing/tempo-values.yaml --wait --timeout 10m
	helm upgrade --install otel-collector opentelemetry-collector --repo $(OTEL_REPO) --version $(OTELCOL_VERSION) $(NO_REPOS) --kube-context kind-$(CLUSTER) -n tracing \
	  -f k8s/tracing/collector-values.yaml --wait --timeout 5m
	kubectl $(KCTX) -n $(NS) set env deploy/askdocs OTEL_SDK_DISABLED=false
	kubectl $(KCTX) -n $(NS) rollout status deploy/askdocs --timeout=300s

# LLM tracing: Langfuse with its data stores (k8s/langfuse/). Every lab other than Lab 7 stops it,
# through lab-1, because it needs about 1.5 GB of memory.
LANGFUSE_ENV := LANGFUSE_VERSION=$(LANGFUSE_VERSION) LANGFUSE_REPO=$(LANGFUSE_REPO) OTELCOL_VERSION=$(OTELCOL_VERSION) OTEL_REPO=$(OTEL_REPO)
langfuse:
	$(LANGFUSE_ENV) ./scripts/langfuse.sh on

langfuse-off:
	@$(LANGFUSE_ENV) ./scripts/langfuse.sh off

# Dashboards as code: each JSON file in k8s/monitoring/dashboards/ becomes a ConfigMap that Grafana loads.
dashboards:
	kubectl $(KCTX) apply -k k8s/monitoring/dashboards/

askdocs-redeploy:
	docker build -q -t askdocs:lab apps/askdocs
	kind load docker-image askdocs:lab --name $(CLUSTER)
	kubectl $(KCTX) -n $(NS) rollout restart deploy/askdocs
	kubectl $(KCTX) -n $(NS) rollout status deploy/askdocs --timeout=300s

loadgen-redeploy:
	docker build -q -t loadgen:lab apps/loadgen
	kind load docker-image loadgen:lab --name $(CLUSTER)
	kubectl $(KCTX) -n $(NS) rollout restart deploy/loadgen
	kubectl $(KCTX) -n $(NS) rollout status deploy/loadgen --timeout=120s

grafana:
	@echo "Grafana:    http://localhost:3000   (user: admin, password: lab-admin)"
	@echo "Prometheus: kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090 -> http://localhost:9090"

status:
	kubectl $(KCTX) -n $(NS) get pods -o wide

ask:
	@curl -s localhost:8080/ask -H 'content-type: application/json' \
	  -d "{\"question\": \"$(Q)\", \"user\": \"$${ASK_USER:-you}\"}" | python3 -m json.tool

load-on:
	kubectl $(KCTX) -n $(NS) scale deploy/loadgen --replicas=1

load-off:
	kubectl $(KCTX) -n $(NS) scale deploy/loadgen --replicas=0

logs:
	kubectl $(KCTX) -n $(NS) logs deploy/askdocs --tail=50

clean:
	kind delete cluster --name $(CLUSTER)
