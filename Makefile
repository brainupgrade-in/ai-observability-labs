SHELL := /bin/bash
CLUSTER := aiobs
NS := askdocs
KCTX := --context kind-$(CLUSTER)

.PHONY: help cluster images lab-1 lab-2 lab-2-solution lab-3 lab-3-solution askdocs-redeploy grafana status ask load-on load-off logs clean

KPS_VERSION := 94.4.0
KPS_REPO := https://prometheus-community.github.io/helm-charts

help:
	@echo "make cluster   - check tools and create the kind cluster"
	@echo "make lab-1     - build images and deploy Ollama, LiteLLM, AskDocs and the load generator"
	@echo "make lab-2     - install Prometheus + Grafana and scrape LiteLLM and AskDocs"
	@echo "make lab-2-solution - apply the Lab 2 solution (tool and model call counters)"
	@echo "make lab-3     - start state for Lab 3 (Lab 2 solution + starter recording rules + load on)"
	@echo "make lab-3-solution - apply the Lab 3 recording rules solution"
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

lab-1: images
	kubectl $(KCTX) apply -f k8s/base/
	@# Pick up new images and config when lab-1 runs again on an existing cluster.
	kubectl $(KCTX) -n $(NS) rollout restart deploy/litellm deploy/askdocs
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

askdocs-redeploy:
	docker build -q -t askdocs:lab apps/askdocs
	kind load docker-image askdocs:lab --name $(CLUSTER)
	kubectl $(KCTX) -n $(NS) rollout restart deploy/askdocs
	kubectl $(KCTX) -n $(NS) rollout status deploy/askdocs --timeout=300s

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
