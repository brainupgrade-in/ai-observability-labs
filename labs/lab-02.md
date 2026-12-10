# Lab 2: Metrics with Prometheus

**Goal:** install Prometheus and Grafana, scrape the AI gateway and the app, and add two metrics of your own.
**Time:** about 30 minutes.

## What you will build

```
Prometheus --scrapes every 15 s--> LiteLLM /metrics/   (tokens, spend, latency per user)
           --scrapes every 15 s--> AskDocs /metrics    (requests, answer time, and your 2 new counters)
```

A **ServiceMonitor** is a small Kubernetes object that tells Prometheus what to scrape. You will use two:
one for LiteLLM and one for AskDocs (`k8s/monitoring/servicemonitors.yaml`).

## Part 1: Install and check the targets

1. Install the monitoring stack (Prometheus, Grafana, kube-state-metrics and node-exporter):

   ```bash
   make lab-2
   ```

   This takes 3–5 minutes the first time.

2. Open the Prometheus UI in a second terminal:

   ```bash
   kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
   ```

   Go to http://localhost:9090 > **Status** > **Target health**. Find `askdocs` and `litellm`. Both should be **UP**.
   A new ServiceMonitor can take 1–2 minutes to appear.

3. Make sure the simulated users are running (`make load-on`), so there is data to look at.

## Part 2: Read the gateway metrics

Run each query in the Prometheus **Query** page. Use the **Table** tab.

| Query | What it shows |
|---|---|
| `litellm_input_tokens_metric_total` | Tokens the model **read**, one line per label set. This is a **counter**: it only goes up. |
| `sum by (end_user) (litellm_input_tokens_metric_total)` | Input tokens per user |
| `sum by (end_user) (litellm_spend_metric_total)` | Spend in US dollars per user, at made-up lab prices ($1 per million input tokens and $5 per million output tokens for the `small` model) |
| `litellm_in_flight_requests` | Requests the gateway is working on right now. This is a **gauge**: it goes up and down. |
| `askdocs_request_duration_seconds_bucket` | How long answers take, as a **histogram**: a count of answers per time bucket |

Answer these questions with the queries above:
- Which user has read the most tokens so far?
- How many answers took 10 seconds or less? (Look at the line with `le="10.0"`.)

## Part 3: Add two metrics to AskDocs

AskDocs already counts requests and measures answer time. You will add:

| Metric | Type | Label |
|---|---|---|
| `askdocs_tool_calls_total` | counter | `tool` (`search_docs` or `get_doc`) |
| `askdocs_model_calls_total` | counter | none |

1. Open `apps/askdocs/app/metrics.py`. Find the comment `Lab 2, task 2` and add the two counters.
   Copy the style of `REQUESTS`.
2. Open `apps/askdocs/app/main.py`. Import the two counters. At the comment `Lab 2, task 2`, add:
   - one `TOOL_CALLS.labels(tool=name).inc()` for each name in `tool_calls`
   - `MODEL_CALLS.inc(len(ai))`
3. Rebuild and redeploy:

   ```bash
   make askdocs-redeploy
   ```

4. Wait 10 seconds, ask a question with `make ask Q='How many API keys can I create?'`, then query:

   ```
   askdocs_tool_calls_total
   askdocs_model_calls_total
   ```

Stuck? Run `make lab-2-solution`. It copies the solution from `labs/solutions/lab-02/` and redeploys.

## Part 4: Labels and cardinality

Every different set of label values is a separate **time series**, and Prometheus stores each one.
Count the LiteLLM series:

```
count({__name__=~"litellm_.*"})
```

Now look at the labels on `litellm_input_tokens_metric_total`. The `end_user` label is there because we turned it on in
`k8s/base/20-litellm.yaml` (`enable_end_user_cost_tracking_prometheus_only`). It is off by default.

Think about it: with 5 users this is fine. With 50,000 users, each metric would get 50,000 times more series.
That is why, in your own counters, you used a `tool` label (2 values) and **no** user label.

## Check your understanding

- `askdocs_requests_total` went from 10 to 12 in one minute. Is that the number of requests in that minute, or since the pod started?
- Why does a restart of the AskDocs pod not break a query like `rate(askdocs_requests_total[5m])`? (We use `rate` in Lab 3.)
- Which label would be a bad idea on `askdocs_requests_total`: `status`, `question`, or `model`? Why?

## If something goes wrong

| Problem | Fix |
|---|---|
| `litellm` target is DOWN with `401` | The ServiceMonitor must send the gateway key. Check `authorization` in `servicemonitors.yaml`. |
| A target is missing | Check that the Service has the label `app: <name>` and a port named `http`. |
| Your new metric does not appear | Wait 10 seconds after `make askdocs-redeploy`, ask a question, then check `kubectl -n askdocs logs deploy/askdocs`. |
| Grafana or Prometheus pods are Pending | Docker needs more memory. Give it at least 11 GB. |
