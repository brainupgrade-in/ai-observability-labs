# Lab 3: PromQL that finds problems

**Goal:** use PromQL to answer the questions people ask about an AI app: how busy it is, how slow it is, who uses the
most tokens, and where the time goes. Then save the important queries as recording rules.
**Time:** about 40 minutes, plus 10 minutes of load before you start.

## Start

```bash
make lab-3
```

This applies the Lab 2 solution, adds the starter recording rules and turns on the simulated users.
**Wait 10 minutes** so there is data. Then open Prometheus:

```bash
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```

Go to http://localhost:9090 and use the **Query** page. Your numbers will differ from the examples below.

## The three functions you use every day

| Function | What it does | Example |
|---|---|---|
| `rate(x[5m])` | Per-second increase of a counter, averaged over 5 minutes. Handles pod restarts. | `rate(askdocs_requests_total[5m])` |
| `sum by (label) (...)` | Adds lines together, keeping only the label you name | `sum by (end_user) (...)` |
| `topk(n, ...)` | Keeps the n biggest lines | `topk(3, ...)` |

Also useful: `increase(x[10m])` is the total increase over 10 minutes. It is the same as `rate(x[10m]) * 600`.

## Part 1: How busy is the app?

```
sum(rate(askdocs_requests_total[5m])) * 60
```

This is questions answered per minute. Example: `2.3`.

**Task 1:** change the query to show questions per minute **by status**.

## Part 2: Who uses the tokens?

Tokens are what you pay for, so this is the most important part.

| Query | Question it answers |
|---|---|
| `sum by (end_user) (rate(litellm_input_tokens_metric_total[10m])) * 60` | Input tokens per minute, per user |
| `topk(1, sum by (end_user) (increase(litellm_input_tokens_metric_total[10m])))` | Which user read the most tokens in the last 10 minutes? |
| `sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_output_tokens_metric_total[10m]))` | Input tokens per output token |
| `sum(rate(litellm_spend_metric_total[10m])) * 3600` | Spend per hour at the current pace, in US dollars |

**Task 2:** find the user with the highest token use. Is it a person or the `status-bot`?

**Task 3:** write a query for **input tokens per model call, per user**. Divide the token increase by the request increase:

```
sum by (end_user) (increase(litellm_input_tokens_metric_total[10m]))
/
sum by (end_user) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions"}[10m]))
```

Which user sends the biggest prompt per call? Run the query again in 10 minutes. Is that number going up for one user?
Write down your answer. It may have stopped growing already. Lecture 3.6 explains why, and Section 9 fixes it.

## Part 3: Where does the time go?

Answer time is stored as a **histogram**. `histogram_quantile` turns it into a percentile:

```
histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[10m])))
```

This is the **p95**: 95% of answers were faster than this number. Example: `15` seconds.

| Query | What it shows |
|---|---|
| The query above with `0.5` instead of `0.95` | p50, the typical answer time |
| `histogram_quantile(0.95, sum by (le) (rate(litellm_llm_api_latency_metric_bucket[10m])))` | p95 time for **one model call** |
| `sum(rate(askdocs_model_calls_total[10m])) / sum(rate(askdocs_requests_total[10m]))` | Model calls per question (from your Lab 2 counter) |

**Task 4:** one question takes about 2 model calls. Each call has a p95 of about 12 seconds. Does that explain most of
the answer time? What does this tell you about where to make the app faster?

## Part 4: RED for the app, USE for the machine

**RED** is for services: **R**ate, **E**rrors, **D**uration.
**USE** is for resources such as CPU and memory: **U**tilization, **S**aturation, **E**rrors.

| Signal | Query |
|---|---|
| Rate | `sum(rate(askdocs_requests_total[5m]))` |
| Errors (share of failed questions) | `sum(rate(askdocs_requests_total{status="error"}[5m])) / sum(rate(askdocs_requests_total[5m]))` |
| Duration | the p95 query from Part 3 |
| CPU utilization | `1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m]))` |
| CPU saturation | `node_load1 / count without (cpu, mode) (node_cpu_seconds_total{mode="idle"})` (above 1 means work is waiting) |
| CPU per pod | `sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="askdocs", container!=""}[5m]))` |

Notes:
- The errors query returns **an empty result** when there are no errors, because no series exists yet.
  Add `or vector(0)` at the end to always get a number.
- In kind, node-exporter sees your **whole laptop**, not only the cluster. Use the per-pod query for the cluster's share.

**Task 5:** which pod uses the most CPU? Why is that the bottleneck for answer time?

## Part 5: Save queries as recording rules

Queries like p95 are slow to run again and again on a dashboard. A **recording rule** runs the query every 30 seconds
and saves the result as a new metric.

1. Open `k8s/monitoring/recording-rules.yaml`. It has one rule: `end_user:litellm_input_tokens:rate5m`.
2. At `Lab 3, task 4`, add two rules (this is Task 6 of this lab):
   - `end_user:litellm_spend_usd:increase1h`: spend per user in the last hour
   - `job:askdocs_request_duration_seconds:p95_5m`: p95 answer time over 5 minutes
3. Apply the file:

   ```bash
   kubectl apply -f k8s/monitoring/recording-rules.yaml
   ```

4. In Prometheus, open **Status** > **Rules**. Your rules should show as **OK** within a minute.
   Query them by name, for example `end_user:litellm_spend_usd:increase1h`.

Stuck? Run `make lab-3-solution`.

## Check your understanding

- Why do we use `rate()` on a counter rather than the raw value?
- p50 is 8 seconds and p95 is 15 seconds. Which one would you put in a promise to users, and why?
- The status bot asks a tiny question every minute. Why can it still be the biggest token user?
- Name the recording rule format: `level:metric:operation`. What is the level in `end_user:litellm_input_tokens:rate5m`?

## If something goes wrong

| Problem | Fix |
|---|---|
| Queries return nothing | Is the load running (`make status`)? Wait 10 minutes. Check the time range in the UI. |
| `histogram_quantile` returns `NaN` | No requests in the window. Use a longer window, such as `[15m]`. |
| Rule shows an error on the Rules page | Check the YAML indentation and run the `expr` in the Query page first. |
