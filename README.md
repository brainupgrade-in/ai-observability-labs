# AI Observability Labs

Hands-on labs for the course **Observability for AI Workloads: OTel, Prometheus, Grafana**.

You run a small AI agent app on a local Kubernetes cluster. Then you add metrics, logs, traces, LLM tracing,
alerts and token-cost control, one lab at a time.

## What you need

- A laptop with **16 GB RAM** (give Docker at least 11 GB: Lab 7 with Langfuse peaks at about 10 GB) and about 10 GB of free disk.
- Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm and make.
- curl and python3 (`make ask` uses them to send a question and print the reply).
- **No GPU and no paid API key.** The model runs on your CPU with Ollama.

## Start

```bash
make cluster   # create the kind cluster "aiobs"
make lab-1     # deploy the AI app (first run downloads a 2 GB model)
make ask Q='Which regions do you support?'
```

Then follow the lab guides in order: [labs/lab-01.md](labs/lab-01.md), [labs/lab-02.md](labs/lab-02.md), [labs/lab-03.md](labs/lab-03.md), [labs/lab-04.md](labs/lab-04.md), [labs/lab-05.md](labs/lab-05.md), [labs/lab-06.md](labs/lab-06.md), [labs/lab-07.md](labs/lab-07.md), [labs/lab-08.md](labs/lab-08.md), [labs/lab-09.md](labs/lab-09.md), then the capstone [labs/lab-10.md](labs/lab-10.md).

## What is inside

| Path | What it is |
|---|---|
| `apps/askdocs` | AskDocs: a LangGraph agent with 2 tools that answers questions about the made-up "Nimbus Cloud" product |
| `apps/loadgen` | Simulated users plus an automated status bot |
| `k8s/base` | Ollama (llama3.2:3b on CPU), the LiteLLM gateway, AskDocs and the load generator |
| `k8s/monitoring` | kube-prometheus-stack values (with the Alertmanager routes), the ServiceMonitors and the recording rules |
| `k8s/monitoring/dashboards` | Grafana dashboards as JSON (RED and token economics), loaded by the Grafana sidecar |
| `k8s/logging` | Helm values for Loki (stores the logs) and Alloy (collects the pod logs) |
| `k8s/tracing` | Helm values for Tempo (stores the traces) and the OpenTelemetry Collector (receives and forwards them) |
| `k8s/langfuse` | Helm values for Langfuse, our own small ClickHouse and SeaweedFS pods, and the extra Collector pipeline to Langfuse |
| `k8s/alerting` | The SLO and cost alert rules, and a small alert receiver that prints the alerts Alertmanager sends |
| `k8s/tokenops` | A small Postgres database for the LiteLLM gateway: it keeps the gateway keys, teams, budgets and spend |
| `scripts/tokenops.sh` | Makes the gateway keys and teams, and lists them (used by `make lab-9` and `make keys`) |
| `scripts/langfuse.sh` | Starts and stops Langfuse, and sets up its prompt and model prices (used by `make lab-7`) |
| `scripts/drill.sh` | The capstone drill: starts and ends "the night", and prints the spend (used by `make drill`, `make lab-10-solution` and `make spend`). Read it only after the drill. |
| `labs/capstone-rca-template.md` | The template for the capstone root-cause note |
| `labs/solutions` | Solution files, applied with `make lab-N-solution` |
| `labs/` | One guide per lab |

## Labs

| Lab | Topic | Status |
|---|---|---|
| 1 | Run the AI app on Kubernetes | ready |
| 2 | Metrics with Prometheus | ready |
| 3 | PromQL for AI apps | ready |
| 4 | [Grafana dashboards as code](labs/lab-04.md) | ready |
| 5 | [Logs with Loki and Alloy](labs/lab-05.md) | ready |
| 6 | [Traces with OpenTelemetry and Tempo](labs/lab-06.md) | ready |
| 7 | [LLM tracing with Langfuse](labs/lab-07.md) | ready |
| 8 | [Alerts and SLOs](labs/lab-08.md) | ready |
| 9 | [TokenOps: measure, cap, cut](labs/lab-09.md) | ready |
| Capstone | [The AI bill doubled overnight](labs/lab-10.md) | ready |

## Clean up

```bash
make clean   # deletes the kind cluster
```
