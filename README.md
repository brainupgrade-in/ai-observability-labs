# AI Observability Labs

Hands-on labs for the course **Observability for AI Workloads: OTel, Prometheus, Grafana**.

You run a small AI agent app on a local Kubernetes cluster. Then you add metrics, logs, traces, LLM tracing,
alerts and token-cost control, one lab at a time.

## What you need

- A laptop with **16 GB RAM** (Docker needs at least 8 GB) and about 10 GB of free disk.
- Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm and make.
- **No GPU and no paid API key.** The model runs on your CPU with Ollama.

## Start

```bash
make cluster   # create the kind cluster "aiobs"
make lab-1     # deploy the AI app (first run downloads a 2 GB model)
make ask Q='Which regions do you support?'
```

Then follow the lab guides in order: [labs/lab-01.md](labs/lab-01.md), [labs/lab-02.md](labs/lab-02.md), [labs/lab-03.md](labs/lab-03.md).

## What is inside

| Path | What it is |
|---|---|
| `apps/askdocs` | AskDocs: a LangGraph agent with 2 tools that answers questions about the made-up "Nimbus Cloud" product |
| `apps/loadgen` | Simulated users plus an automated status bot |
| `k8s/base` | Ollama (llama3.2:3b on CPU), the LiteLLM gateway, AskDocs and the load generator |
| `k8s/monitoring` | kube-prometheus-stack values and the ServiceMonitors |
| `labs/solutions` | Solution files, applied with `make lab-N-solution` |
| `labs/` | One guide per lab |

## Labs

| Lab | Topic | Status |
|---|---|---|
| 1 | Run the AI app on Kubernetes | ready |
| 2 | Metrics with Prometheus | ready |
| 3 | PromQL for AI apps | ready |
| 4 | Grafana dashboards | planned |
| 5 | Logs with Loki and Alloy | planned |
| 6 | Traces with OpenTelemetry and Tempo | planned |
| 7 | LLM tracing with Langfuse | planned |
| 8 | Alerts and SLOs | planned |
| 9 | TokenOps: measure, cap, cut | planned |
| Capstone | "The AI bill doubled overnight" | planned |

## Clean up

```bash
make clean   # deletes the kind cluster
```
