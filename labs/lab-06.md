# Lab 6: Traces with OpenTelemetry and Tempo

**Goal:** trace each question through AskDocs with OpenTelemetry, store the traces in Tempo, jump between
metrics, traces and logs, and find the slow step of one slow question.
**Time:** about 45 minutes, plus 10 minutes of load before you start.

## What you will build

```
AskDocs (OpenTelemetry SDK) --spans, OTLP/HTTP :4318--> OpenTelemetry Collector --OTLP/gRPC :4317--> Tempo (:3200)
   |  latency histogram + trace_id ("exemplar")          memory_limiter -> batch                       |
   |  log lines + trace_id                                                                              |
   v                                                                                                    v
Prometheus, Loki  <------------------------------ Grafana > Explore ------------------------------> traces
                    metric -> trace (exemplar)    trace -> logs    log line -> trace
```

- A **span** is one timed step, such as "one call to the model". It has a name, a start, a duration and
  attributes (key-value facts).
- A **trace** is all the spans of one request, joined in a tree. Each span knows its **parent** span.
- **Context** is the trace ID and the current span ID. The code passes it along, so a new span knows its parent.
  Between services it travels in an HTTP header called `traceparent`.
- **OpenTelemetry** (OTel) is the open standard for traces, metrics and logs. The **SDK** is the library in the
  app. **OTLP** is its protocol for sending data.
- The **Collector** receives spans, processes them and sends them on. **Tempo** stores them.

New in this lab, all in the namespace `tracing`, installed with pinned Helm charts:

| Component | Helm chart | Image | Settings file |
|---|---|---|---|
| Tempo | `grafana-community/tempo` 3.2.1 | `grafana/tempo:3.1.1` | `k8s/tracing/tempo-values.yaml` |
| OpenTelemetry Collector | `open-telemetry/opentelemetry-collector` 0.184.3 | `otel/opentelemetry-collector:0.166.0` | `k8s/tracing/collector-values.yaml` |

Tempo runs as **one pod** ("monolithic" mode). It keeps traces on the pod's own disk for 24 hours.

The tracing code in AskDocs has been there since Lab 1, but it was **off**. The standard OTel setting
`OTEL_SDK_DISABLED: "true"` in `k8s/base/30-askdocs.yaml` turns it off. `make lab-6` sets it to `"false"`.

## Start

```bash
make lab-6
```

This brings the cluster to the end of Lab 5 (load on). Then it installs Tempo and the Collector, and turns
tracing on in AskDocs. It takes 3–6 minutes.

**Wait 10 minutes** so there are traces to look at.

## Part 1: Spans in AskDocs

1. Check the two new pods:

   ```bash
   kubectl -n tracing get pods
   ```

   You should see:

   ```
   NAME                              READY   STATUS    RESTARTS   AGE
   otel-collector-5c5d49c64d-ltzbf   1/1     Running   0          5m
   tempo-0                           1/1     Running   0          6m
   ```

2. Open `apps/askdocs/app/tracing.py`. It sets up the SDK in 3 steps:

   | Step | Code | What it does |
   |---|---|---|
   | 1 | `TracerProvider()` | Creates the tracer. It reads the service name `askdocs` from `OTEL_SERVICE_NAME`. |
   | 2 | `BatchSpanProcessor(OTLPSpanExporter())` | Keeps finished spans in memory and sends them in batches to `OTEL_EXPORTER_OTLP_ENDPOINT` (the Collector) |
   | 3 | `FastAPIInstrumentor...` and `HTTPX2ClientInstrumentor...` | **Auto-instrumentation**: one span for each HTTP request AskDocs receives, and one for each HTTP call it makes to the gateway |

   Auto-instrumentation needs no other code changes. The libraries are pinned in `apps/askdocs/requirements.txt`.

3. Auto-instrumentation sees HTTP, but not the agent. So AskDocs also creates its own spans:

   | Span name | Where in the code | One per |
   |---|---|---|
   | `POST /ask` | automatic (FastAPI) | question |
   | `invoke_agent AskDocs` | `main.py` | agent run |
   | `step model`, `step tools` | `agent.py`, function `step` | step of the LangGraph graph |
   | `chat small`, `chat premium` | `agent.py`, function `call_model` | model call |
   | `POST` | automatic (httpx2) | HTTP call to the gateway |
   | `execute_tool search_docs`, `execute_tool get_doc` | `tools.py`, function `_tool_span` | tool call |

   The names `invoke_agent`, `chat` and `execute_tool` come from the OpenTelemetry **GenAI semantic conventions**
   (Part 3). The `step` spans are our own.

4. Context at work. Look at `call_model` in `agent.py`: it never passes a trace ID. The SDK keeps the current span
   in the context, so `with tracer.start_as_current_span(...)` makes the new span a child of the current one.
   The `POST` span then adds the `traceparent` header to the call to the gateway.

## Part 2: The Collector pipeline

1. Open `k8s/tracing/collector-values.yaml` and find `config:`. A Collector **pipeline** has 3 parts:

   | Part | Here | What it does |
   |---|---|---|
   | receiver | `otlp` | Accepts OTLP on port 4317 (gRPC) and 4318 (HTTP). AskDocs uses HTTP. |
   | processor | `memory_limiter` | Refuses new data when the Collector is close to its memory limit, instead of crashing. Always first. |
   | processor | `batch` | Groups spans into batches: up to 512 spans or 5 seconds, whichever comes first |
   | exporter | `otlp_grpc/tempo` | Sends the batches to Tempo on port 4317 |
   | exporter | `debug` | Writes one short line per batch to the Collector's own log |

   The `service.pipelines.traces` block joins them: `receivers: [otlp]`, `processors: [memory_limiter, batch]`,
   `exporters: [otlp_grpc/tempo, debug]`.

2. See batches arrive:

   ```bash
   kubectl -n tracing logs deploy/otel-collector --since=1m | grep -o '"resource spans".*'
   ```

   You should see lines like these, one per batch:

   ```
   "resource spans": 1, "spans": 14}
   "resource spans": 1, "spans": 5}
   ```

3. The Collector also counts what it does. Prometheus scrapes these counters (the chart creates a ServiceMonitor).
   Open Prometheus as in Lab 2 (`kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090`)
   and run:

   ```
   sum(rate(otelcol_receiver_accepted_spans[5m])) * 60
   ```

   ```
   sum by (exporter) (rate(otelcol_exporter_sent_spans[5m])) * 60
   ```

   The first is spans received per minute. The second is spans sent per minute, for each exporter. In a healthy
   pipeline the numbers are about the same. If `otelcol_exporter_send_failed_spans` appears and grows,
   the Collector cannot reach Tempo.

   Prometheus adds the note `metric might not be a counter, name does not end in _total`. The Collector names its
   counters without `_total`. The query still works.

## Part 3: Your first trace in Grafana

Open http://localhost:3000 (`admin` / `lab-admin`) and go to **Explore**. At the top left, pick the data source
**Tempo**. Set the time range (top right) to **Last 15 minutes**.

1. Under **Query type**, click **Search**. Set **Service Name** to `askdocs` and **Span Name** to `POST /ask`.
   Click **Run query**. You see a table of traces: one row per question, with its start time and duration.

2. Click a **Trace ID** with a duration of 8 seconds or more. The trace opens on the right, as a **waterfall**:
   one bar per span, children below and indented under their parent. A typical question looks like this:

   ```
   POST /ask                              8.5 s
     invoke_agent AskDocs                 8.5 s
       step model                         1.7 s
         chat small                       1.7 s
           POST                           1.7 s
       step tools                         2 ms
         execute_tool search_docs         0 ms
       step model                         6.8 s
         chat small                       6.8 s
           POST                           6.8 s
   ```

   This is the agent loop: the model asks for a tool, the tool runs, and the model writes the answer.

3. Click the first `chat small` row to open its details (below the row). Under **Span attributes** you see the
   GenAI attributes:

   | Attribute | Example | Meaning |
   |---|---|---|
   | `gen_ai.operation.name` | `chat` | The kind of GenAI operation |
   | `gen_ai.provider.name` | `openai` | The API the model is called through (the gateway speaks the OpenAI API) |
   | `gen_ai.request.model` | `small` | The model name we asked for |
   | `gen_ai.request.temperature` | `0` | A request setting |
   | `gen_ai.response.model` | `small` | The model name in the answer |
   | `gen_ai.response.id` | `chatcmpl-...` | The ID of the answer, from the gateway |
   | `gen_ai.response.finish_reasons` | `["tool_calls"]` | Why the model stopped: it asked for a tool. The last call says `["stop"]`. |
   | `server.address`, `server.port` | `litellm`, `4000` | Where the call went |

   The **semantic conventions** are agreed names for attributes, so every tool reads them the same way.
   The GenAI conventions are still marked **Development**: names can still change. AskDocs takes the names from
   the pinned package `opentelemetry-semantic-conventions==0.67b1`, so a version update shows any rename.
   Instrumentation libraries that write these attributes for you use the setting
   `OTEL_SEMCONV_STABILITY_OPT_IN=gen_ai_latest_experimental` to switch to the newest names. AskDocs sets the
   attributes itself, so it does not need it.

4. The span does **not** hold the prompt or the answer. The conventions call those `gen_ai.input.messages` and
   `gen_ai.output.messages`, and they are **opt-in**: off unless you turn them on. Keep them off here, for the
   same reasons as in the logs (Lab 5).

5. Something is missing: the token counts. You add them in Task 1.

**TraceQL** is Tempo's query language. A query in `{ }` picks spans by their attributes. Click **TraceQL**
(next to **Search**) and run each query:

6. Every model call to the `premium` model:

   ```
   { span.gen_ai.request.model = "premium" }
   ```

7. Every failed tool call. (Lab 5 made about 1 in 10 `search_docs` calls fail after 2 seconds.)

   ```
   { span.gen_ai.tool.name = "search_docs" && status = error }
   ```

   Open one. The `execute_tool search_docs` bar is red and takes 2 seconds. Its attribute `error.type` is
   `index_timeout`.

8. Questions that took more than 15 seconds:

   ```
   { name = "POST /ask" && duration > 15s }
   ```

## Part 4: Add the token counts to the model call span

**Task 1: add `gen_ai.usage.input_tokens` and `gen_ai.usage.output_tokens` to each `chat` span.**

1. Open `apps/askdocs/app/agent.py`. Find the comment `Lab 6, task 1` in the function `call_model`.
2. Replace the comment with these 2 lines, with the same indent as the comment (12 spaces). `span` is the model call
   span, and `usage` already holds the token counts:

   ```python
   span.set_attribute(gen_ai.GEN_AI_USAGE_INPUT_TOKENS, usage.get("input_tokens", 0))
   span.set_attribute(gen_ai.GEN_AI_USAGE_OUTPUT_TOKENS, usage.get("output_tokens", 0))
   ```

   `gen_ai.GEN_AI_USAGE_INPUT_TOKENS` is the constant for the name `gen_ai.usage.input_tokens`.
3. Rebuild and redeploy:

   ```bash
   make askdocs-redeploy
   ```

4. Wait 3 minutes. In Explore (Tempo, **TraceQL**, **Last 15 minutes**), run:

   ```
   { span.gen_ai.usage.input_tokens > 0 }
   ```

   You should see only traces from after your change. Open one: its `chat` spans now show
   `gen_ai.usage.input_tokens` and `gen_ai.usage.output_tokens`. A model call reads about 200–300 tokens here.

   The redeploy also cleared the chat history that AskDocs keeps in memory. So the `status-bot` prompt starts
   small again, and grows with each run (Lab 3). You use this in Part 7.

Stuck? Run `make lab-6-solution`. It copies the solution for both tasks from `labs/solutions/lab-06/` and redeploys.

## Part 5: From a metric to a trace (exemplars)

An **exemplar** is one example measurement with a trace ID attached. AskDocs adds the trace ID of each question
when it records the answer time in the histogram `askdocs_request_duration_seconds`. Look for `exemplar=` in
`apps/askdocs/app/main.py`.

Two settings make it work. Both are in `k8s/monitoring/values.yaml`:

| Setting | What it does |
|---|---|
| `enableFeatures: [exemplar-storage]` | Prometheus keeps the exemplars it scrapes. It is off by default. |
| `exemplarTraceIdDestinations` | Grafana turns the exemplar label `trace_id` into a link to the Tempo data source |

1. In Explore, pick the data source **Prometheus**, switch to **Code** and set **Last 1 hour**. Run:

   ```
   histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[5m])))
   ```

2. Open **Options** under the query and turn on **Exemplars**. Run the query again. You should see small
   diamonds on the graph. Each diamond is one question.
3. Point at a high diamond. The tooltip shows its value (the answer time in seconds) and its `trace_id`.
   Click **View trace**. The trace opens next to the graph.

The p95 line tells you **that** answers are slow. The exemplar gives you **one slow answer** to look at.

## Part 6: From a trace to its logs, and back

The Lab 5 log lines are the other half of the story. Join them by the trace ID.

**Task 2: add the field `trace_id` to every AskDocs log line.**

1. Open `apps/askdocs/app/logs.py`. Find the comment `Lab 6, task 2` in the function `log_event`.
2. Replace the comment with these 3 lines. `current_trace_id()` (from `tracing.py`) returns the trace ID of the
   current request, or `None` when tracing is off:

   ```python
   trace_id = current_trace_id()
   if trace_id:
       line["trace_id"] = trace_id
   ```

3. Rebuild and redeploy:

   ```bash
   make askdocs-redeploy
   ```

4. Wait 2 minutes. Check the newest log lines:

   ```bash
   kubectl -n askdocs logs deploy/askdocs --tail=50 | grep '"trace_id"' | tail -2
   ```

   You should see `"trace_id": "..."` at the end of each JSON line: 32 hex characters.

Grafana already knows how to use the field. Both links are set in `k8s/monitoring/values.yaml`:

| Link | Setting | Where you see it |
|---|---|---|
| log line -> trace | `derivedFields` on the Loki data source | a **View trace** link in the details of a log line that has `trace_id` |
| trace -> logs | `tracesToLogsV2` on the Tempo data source | a **Related logs** button on a trace and on each span |

5. **Trace to logs.** Open a trace from after your change (Part 3, step 1). Click **Related logs** at the top
   right of the trace. (Each span's details have the same button.) Loki opens next to the trace with this query:

   ```
   {app="askdocs"} | json | trace_id="<the trace ID>"
   ```

   You should see the log lines of this one question: `model_call`, `tool_call`, `model_call` and `request`.

6. **Log line to trace.** In Explore, pick **Loki** and run:

   ```
   {app="askdocs"} | json | event="tool_call" | status="error"
   ```

   Click a log line from after your change to open its details. Under **Links**, next to `trace_id`, click
   **View trace**. The trace of that failed tool call opens.

Stuck? Run `make lab-6-solution`.

## Part 7: Trace one slow question and find the slow step

1. In Explore (Tempo, **TraceQL**, **Last 15 minutes**), find the slow questions:

   ```
   { name = "POST /ask" && duration > 15s }
   ```

   Click the **Duration** column header to sort the table. Open the trace with the longest duration.

2. Read the waterfall from top to bottom. Which bar is the longest? Name the slow step with 3 facts:
   - the span name (for example the second `chat premium`)
   - its duration, and its share of the whole question
   - one attribute that explains it (for example `gen_ai.usage.input_tokens`, or `error.type` on a tool span)

3. Is it the same for every question? TraceQL can also turn spans into numbers. Run this query, with **Last 1 hour**:

   ```
   { resource.service.name = "askdocs" && span.gen_ai.operation.name != "" } | quantile_over_time(duration, .95) by (name)
   ```

   Grafana draws one line per span name: the p95 duration of each kind of step. Compare `chat small`,
   `chat premium` and `execute_tool search_docs`. Tempo rounds these durations up to fixed steps (for example
   2.15 s, 8.59 s, 17.18 s), so read them as a rough size, not an exact number. For smoother lines, open
   **Metrics Options** and set **Step** to `5m`.

4. Answer:
   - Which step takes most of the time in a slow question: a model call or a tool call?
   - Look at `gen_ai.usage.input_tokens` on the slow `chat` span. Is the prompt large? If not, what else could
     make one model call slow? (Hint: open 2 other slow traces from the same minute. One Ollama pod runs one model call at a time; the others
     wait in a queue.)
   - Do failed `search_docs` calls make questions slower? By how much?
   - Run `{ span.gen_ai.request.model = "premium" }` (the status bot). Open an old and a new trace.
     Which attribute grows over time, and why? (Hint: Lab 3.)

<details><summary>What we found</summary>

The slowest question in our run took 19.8 s. Its second `chat small` call took 13.7 s: 69% of the question.
It read only 222 input tokens, so the prompt was not the reason. During those 13.7 s, the model calls of
2 other questions were ahead of it. The one model server runs one call at a time, so this call waited in the queue
before it ran.
The slow step is **waiting for the model**, not the code. The fix is more model capacity, or fewer and smaller calls
(Section 9).

A failed `search_docs` call adds 2.0 s (the injected timeout). The model then answers without the docs.

The status bot's `gen_ai.usage.input_tokens` grew from 266 to 839 per call in 10 minutes. It keeps its chat
history and sends all of it again on each run.
</details>

## Stretch task

Put exemplars on the RED dashboard, so the jump to a trace works there too.

1. Open the dashboard **AskDocs RED** (`/d/askdocs-red`). Edit the panel **Duration: answer time p50 and p95**
   (point at it and press `e`).
2. Query A reads the recording rule `job:askdocs_request_duration_seconds:p95_5m`. A recording rule has no
   exemplars. Change it to the raw histogram from Part 5:
   `histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[5m])))`
3. Open **Options** under query A and turn on **Exemplars**. Click **Back to dashboard**. Point at a diamond and
   click **View trace**.
4. To keep it, save it as code, as in Lab 4 Part 5. Or discard the change.

## Check your understanding

- A trace has 10 spans. How does Tempo know which span is the parent of which?
- Auto-instrumentation gave you `POST /ask` and `POST`. Why did AskDocs still need its own spans?
- Why do the `memory_limiter` and `batch` processors sit in the Collector, and not in the app?
- The p95 graph shows a spike at 10:42. Which 2 clicks take you to the logs of one slow question at 10:42?
- Logs (Lab 5) and traces both have the user and the duration. Name one question that only the trace can answer.

## If something goes wrong

| Problem | Fix |
|---|---|
| The data source **Tempo** is missing in Explore | Run `make lab-2`, then `make tracing`. The data source comes from `k8s/monitoring/values.yaml`. |
| Search finds no traces | Wait 1 minute: Tempo shows a trace a few seconds after its last span. Check that the load is on (`make status`) and that tracing is on: `kubectl -n askdocs get deploy askdocs -o yaml \| grep -A1 OTEL_SDK_DISABLED` shows `"false"`. If not, run `make tracing`. |
| The Collector log shows no `"spans"` lines | AskDocs cannot reach the Collector. Check `kubectl -n tracing get svc otel-collector` and the AskDocs logs for `Failed to export`. |
| `otelcol_exporter_send_failed_spans` grows | The Collector cannot reach Tempo. Check `kubectl -n tracing get pods`. |
| No diamonds in Part 5 | Turn on **Exemplars** under **Options**. Exemplars exist only for questions after `make lab-6`. Use **Last 1 hour**. |
| No **View trace** on a log line | The line is from before Task 2, so it has no `trace_id`. Pick a newer line. |
| **Related logs** shows nothing | The trace is from before Task 2. Pick a newer trace. |
| The TraceQL metrics query in Part 7 shows an error | Check the time range (**Last 1 hour** or shorter) and copy the query again: the `{ }` part must come first. |
| `tempo-0` restarts | Docker needs more memory. Check with `docker stats --no-stream aiobs-control-plane`. |

## Clean up / reset

- To go back to the start of this lab, put the starter code back and redeploy:

  ```bash
  git checkout apps/askdocs/app/agent.py apps/askdocs/app/logs.py
  make askdocs-redeploy
  ```

- `make lab-6` also resets the lab. It reinstalls Tempo and the Collector with the settings from Git.
- Keep the cluster running for Lab 7. Tempo and the Collector stay on. (`make lab-7` stops Loki and Alloy to
  make room for Langfuse.) To stop the simulated users
  for now: `make load-off`.

## Reference values

Measured on 2026-12-08 between 22:05 and 22:17 (local time), with the standard load (`make load-on`: 5 users and the
status bot) running for more than 10 minutes, and the Lab 6 solution applied at 22:05. The redeploy at 22:05
cleared the status bot's chat history. **Your numbers will differ**: they depend on your CPU and on chance
(the tool failures are random).

PromQL: Prometheus **Query** page or Grafana Explore (Prometheus). TraceQL: Grafana Explore (Tempo, **TraceQL**).

| Value | Result | Query | Window |
|---|---|---|---|
| Questions per minute | 3.3 | `sum(rate(askdocs_requests_total[10m]))*60` (PromQL) | 10 min |
| Spans received by the Collector per minute | 32.8 | `sum(rate(otelcol_receiver_accepted_spans[10m])) * 60` (PromQL) | 10 min |
| Spans sent per minute, per exporter | `otlp_grpc/tempo` 32.8, `debug` 32.8 | `sum by (exporter) (rate(otelcol_exporter_sent_spans[10m])) * 60` (PromQL) | 10 min |
| Failed span exports | none (no series) | `sum(otelcol_exporter_send_failed_spans)` (PromQL) | since start |
| Spans per batch (Collector log) | 5 to 14 | `kubectl -n tracing logs deploy/otel-collector --since=1m \| grep -o '"resource spans".*'` | 1 min |
| Spans by name | `POST /ask` 32, `invoke_agent AskDocs` 32, `step model` 64, `chat small` 48, `chat premium` 16, `POST` 64, `step tools` 32, `execute_tool search_docs` 32 | `{ resource.service.name = "askdocs" } \| count_over_time() by (name)` (TraceQL, **Metrics Options** > **Type**: **Instant**) | 10 min |
| Spans in one typical question | 10 | Part 3, step 2 | one trace |
| Questions (traces) | 32 | `{ name = "POST /ask" }` (TraceQL) | 10 min |
| Questions slower than 15 s | 7; slowest 19.8 s | `{ name = "POST /ask" && duration > 15s }` (TraceQL) | 10 min |
| Questions slower than 20 s | 0 | `{ name = "POST /ask" && duration > 20s }` (TraceQL) | 1 hour |
| p95 answer time | 18.9 s | `histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[10m])))` (PromQL) | 10 min |
| p95 duration by span name (Tempo rounds up to steps) | `chat small` 14.1 s, `chat premium` 17.2 s, `execute_tool search_docs` 2 ms, `invoke_agent AskDocs` 27.3 s | `{ resource.service.name = "askdocs" && span.gen_ai.operation.name != "" } \| quantile_over_time(duration, .95) by (name)` (TraceQL, **Metrics Options** > **Type**: **Instant**) | 10 min |
| Traces with a failed `search_docs` call | 6 | `{ span.gen_ai.tool.name = "search_docs" && status = error }` (TraceQL) | 1 hour (about 45 min of traces) |
| Duration of a failed `search_docs` call | 2.00 s | open a trace from the row above | one span |
| Input tokens per model call (`gen_ai.usage.input_tokens`) | `small`: 153–303, mean 262 (44 calls); `premium` (status bot): 266–839, mean 578 (16 calls) | `{ span.gen_ai.usage.input_tokens > 0 } \| select(span.gen_ai.usage.input_tokens, span.gen_ai.request.model)` (TraceQL) | 10 min |
| Slowest question: the slow step | second `chat small`: 13.7 s of 19.8 s (69%), 222 input tokens, 2 other model calls running at the same time | Part 7 | one trace |
| Exemplars stored | 31 (about 1 per question) | Prometheus API `/api/v1/query_exemplars?query=askdocs_request_duration_seconds_bucket` | 10 min |

In the table, `\|` is the pipe sign `|`. Type a plain `|` in Grafana.

Notes:
- The p95 values from Tempo are rounded up to fixed steps, so they do not match the PromQL p95 exactly.
  For exact numbers use the PromQL histogram, or open the traces.
- Memory: the kind node used 7.4–7.6 GiB before the lab and 7.9 GiB after 10 minutes of load
  (`docker stats --no-stream aiobs-control-plane`). The `tracing` namespace itself used 160 MB (Tempo 113 MB,
  Collector 48 MB). Most of the rest is the model server (`ollama`, 3.8 GB) under load.
  PromQL: `sum by (namespace) (container_memory_working_set_bytes{container!=""})`.
