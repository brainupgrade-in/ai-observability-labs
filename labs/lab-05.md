# Lab 5: Logs with Loki and Alloy

**Goal:** collect the logs of every pod with Alloy, store them in Loki, and use LogQL to find every failed tool
call in the last hour.
**Time:** about 40 minutes, plus 10 minutes of load before you start.

## What you will build

```
AskDocs pod --stdout--> one JSON line per request, model call and tool call
     |
     v
Alloy  --reads pod logs through the Kubernetes API--> drops health-check lines --push--> Loki (port 3100)
                                                                                           |
                                                            Grafana > Explore > Loki  <----+  LogQL queries
```

- **Loki** stores logs. It indexes only a few **labels** (such as `namespace` and `app`), not the text of each line.
  That keeps it small and cheap.
- **Alloy** is Grafana's collector. It finds the pods, reads their logs and sends them to Loki.
- **LogQL** is Loki's query language. It looks like PromQL.

Both run in the new namespace `logging`, installed with pinned Helm charts:

| Component | Helm chart | Image | Settings file |
|---|---|---|---|
| Loki | `grafana/loki` 7.7.0 | `grafana/loki:3.6.20` | `k8s/logging/loki-values.yaml` |
| Alloy | `grafana/alloy` 1.16.0 | `grafana/alloy:v1.22.0` | `k8s/logging/alloy-values.yaml` |

Loki runs as **one pod** ("single binary" mode). It keeps logs on the pod's own disk for 24 hours.
If the pod is deleted, the logs are gone. That is fine for a lab.

New in this lab: AskDocs writes **structured logs**: one JSON line per event. Also, about 1 in 10 `search_docs`
calls now fails on purpose. It waits 2 seconds and returns an error, like a search service that times out.
The setting is `TOOL_ERROR_RATE: "0.1"` in `k8s/base/30-askdocs.yaml`. So there are failed tool calls to find.

## Start

```bash
make lab-5
```

This brings the cluster to the end of Lab 4 (load on). Then it installs Loki and Alloy. It takes 3–6 minutes.

**Wait 10 minutes** so there are logs to query.

## Part 1: What AskDocs logs, and what it does not log

1. Look at the newest AskDocs log lines:

   ```bash
   kubectl -n askdocs logs deploy/askdocs --tail=200 | grep '"event"' | tail -3
   ```

   You should see JSON lines like these (your values differ):

   ```
   {"ts": "...", "level": "info", "event": "model_call", "user": "chen", "session": "chen-17967...", "model": "small", "status": "ok", "duration_ms": 6149, "tokens_in": 303, "tokens_out": 62, "tool_calls": 0}
   {"ts": "...", "level": "info", "event": "request", "user": "chen", "session": "chen-17967...", "model": "small", "status": "ok", "duration_ms": 8290, "tokens_in": 578, "tokens_out": 79, "model_calls": 2, "tool_calls": 1}
   {"ts": "...", "level": "info", "event": "tool_call", "user": "status-bot", "session": "status-bot", "tool": "search_docs", "status": "ok", "duration_ms": 0}
   ```

2. AskDocs writes 3 kinds of lines. The field `event` tells them apart:

   | `event` | One line per | Fields |
   |---|---|---|
   | `request` | question | `user`, `session`, `model`, `status`, `duration_ms`, `tokens_in`, `tokens_out`, `model_calls`, `tool_calls` |
   | `model_call` | call to the model, through the gateway | `user`, `session`, `model`, `status`, `duration_ms`, `tokens_in`, `tokens_out`, `tool_calls` |
   | `tool_call` | tool call | `user`, `session`, `tool`, `status`, `duration_ms` |

3. Open `apps/askdocs/app/logs.py`. Read the rules at the top. The logs **never** hold the question, the answer,
   the prompt or the tool output:

   | Log it | Do not log it | Why not |
   |---|---|---|
   | user name, session ID | the question, the answer | They can hold personal data, such as names, emails or customer details |
   | model, tool, status | the full prompt | The prompt is large: about 300–1,600 tokens per call here. It also holds the question. |
   | duration, token counts | the tool output | It is a copy of your docs, so it adds size and no new facts |

4. The other lines in the output (`INFO: ... "POST /ask HTTP/1.1" 200 OK`) are plain text from the web server.
   Structured lines are easier to query, as you will see in Part 3.

## Part 2: Alloy sends the pod logs to Loki

1. Check the two new pods:

   ```bash
   kubectl -n logging get pods
   ```

   You should see:

   ```
   NAME                     READY   STATUS    RESTARTS   AGE
   alloy-56f488bfb4-stbrn   2/2     Running   0          5m
   loki-0                   1/1     Running   0          6m
   ```

2. Open `k8s/logging/alloy-values.yaml` and find `content:`. This is the Alloy pipeline. Each block is a
   **component**, and the data flows from one to the next:

   | Component | What it does |
   |---|---|
   | `discovery.kubernetes "pods"` | Finds every pod in the cluster |
   | `discovery.relabel "pods"` | Sets the Loki labels: `namespace`, `pod`, `container`, `app` |
   | `loki.source.kubernetes "pods"` | Reads the logs of those pods through the Kubernetes API |
   | `loki.process "pods"` | Drops health-check and `/metrics` lines, and 2 labels we do not need |
   | `loki.write "loki"` | Sends the lines to Loki at `http://loki.logging.svc:3100` |

3. See the pipeline as a picture. Open the Alloy UI in a second terminal:

   ```bash
   kubectl -n logging port-forward svc/alloy 12345
   ```

   Go to http://localhost:12345. The first page lists the 5 components. Each one should show **healthy**.
   Click **Graph** (top left). You should see the 5 components in a row, joined by arrows labelled
   **Targets** and **Logs**. Stop the port-forward with Ctrl+C when you are done.

4. Grafana already knows Loki. The data source is set in `k8s/monitoring/values.yaml` (find `additionalDataSources`).
   Check it:

   ```bash
   curl -s -u admin:lab-admin localhost:3000/api/datasources/uid/loki/health
   ```

   You should see `{"message":"Data source successfully connected.","status":"OK"}`.

**Labels, again.** Loki labels work like Prometheus labels: each new set of label values makes a new **stream**
(a separate list of lines). So the user name and the session ID stay **inside** the JSON line. They are not labels.
You read them at query time with `| json`.

## Part 3: LogQL in Grafana

Open http://localhost:3000 (`admin` / `lab-admin`) and go to **Explore** (the compass icon on the left, or
**Menu** > **Explore**). At the top left, pick the data source **Loki**. Above the query box, switch from
**Builder** to **Code**. Set the time range (top right) to **Last 1 hour**.

Type each query below and click **Run query** (the blue button at the top right). Each step adds one new part.
For log queries, Grafana shows a **Logs volume** bar chart and the log lines below it.

1. **Stream selector**: all lines from AskDocs. Every query starts with one.

   ```
   {namespace="askdocs", app="askdocs"}
   ```

2. **Line filter**: keep only lines that contain the text. (`!=` drops them instead.)

   ```
   {app="askdocs"} |= "tool_call"
   ```

   You also see `request` and `model_call` lines. They contain the text `"tool_calls"`, and a line filter
   matches text anywhere in the line. Step 4 fixes this.

3. **Parser**: `| json` turns each JSON field into a label you can use. The fields appear in the list on the
   left of the log lines.

   ```
   {app="askdocs"} | json
   ```

4. **Label filter**: keep only tool call lines.

   ```
   {app="askdocs"} | json | event="tool_call"
   ```

5. Every failed tool call:

   ```
   {app="askdocs"} | json | event="tool_call" | status="error"
   ```

   You should see lines like this one:

   ```
   {"ts": "...", "level": "error", "event": "tool_call", "user": "asha", "session": "asha-17967...", "tool": "search_docs", "status": "error", "duration_ms": 2000}
   ```

   The line says **that** the call failed, but not **why**. You fix that in Part 4.

**Metrics from logs.** Wrap a query in a function, and LogQL counts the lines. These queries return numbers,
like PromQL, and Grafana shows them as a graph. For a table instead, open **Options** under the query and set
**Type** to **Instant**.

6. Failed tool calls in the last hour, by tool:

   ```
   sum by (tool) (count_over_time({app="askdocs"} | json | event="tool_call" | status="error" [1h]))
   ```

7. All tool calls in the last hour, by status (`ok` or `error`):

   ```
   sum by (status) (count_over_time({app="askdocs"} | json | event="tool_call" [1h]))
   ```

8. Input tokens per user in the last 10 minutes, read from the log lines:

   ```
   sum by (user) (sum_over_time({app="askdocs"} | json | event="model_call" | unwrap tokens_in [10m]))
   ```

9. p95 time of one model call, in milliseconds, by model:

   ```
   quantile_over_time(0.95, {app="askdocs"} | json | event="model_call" | unwrap duration_ms [10m]) by (model)
   ```

- `count_over_time(... [1h])` counts the lines in the window. It is like `increase()` in PromQL.
- `unwrap tokens_in` uses the value of a field as the number, so you can add it up or take a percentile.

Answer with the queries:
- How many tool calls failed in the last hour? Which tool? (Query 6)
- What share of all tool calls failed? Divide the two numbers from query 7. Is it close to 10%?
- Query 8: who is on top? Is it the same user as on the Lab 4 token dashboard?

## Part 4: Add the reason to the log line

When a tool call fails, the on-call engineer asks "why?". The log line must answer that.
AskDocs knows 2 reasons:

| Reason code | When |
|---|---|
| `index_timeout` | the docs search did not answer in time (the injected failure) |
| `unknown_doc` | the model asked `get_doc` for a doc name that does not exist |

**Task 1: add the field `error` to the tool call log line.**

1. Open `apps/askdocs/app/tools.py`. Find the comment `Lab 5, task 1` in the function `_log_tool`.
   The span lines at the top of `_log_tool` are for Lab 6 (tracing). Leave them as they are.
2. Add one argument to the `log_event(...)` call: `error=error`. The variable `error` already holds the reason
   code, or `None` when the call worked. `log_event` leaves out fields that are `None`.
3. Rebuild and redeploy:

   ```bash
   make askdocs-redeploy
   ```

4. Wait 5 minutes, so a few calls fail. Then run this in Explore, with the time range **Last 15 minutes**:

   ```
   {app="askdocs"} | json | event="tool_call" | status="error"
   ```

   You should see the new field at the end of the newest lines: `"error": "index_timeout"`.
   Older lines, from before your change, do not have it.

5. Make it short and easy to read. `line_format` rewrites each line with only the fields you name:

   ```
   {app="askdocs"} | json | event="tool_call" | status="error" | line_format "{{.user}} {{.tool}} {{.error}} {{.duration_ms}}ms"
   ```

   You should see lines like `asha search_docs index_timeout 2000ms`.

Stuck? Run `make lab-5-solution`. It copies the solution from `labs/solutions/lab-05/` and redeploys.

**Task 2: every failed tool call in the last hour, by reason.** Set the time range to **Last 1 hour**.
Write a query that counts failed tool calls by `tool` and `error`. Start from query 6 in Part 3.

<details><summary>Answer</summary>

```
sum by (tool, error) (count_over_time({app="askdocs"} | json | event="tool_call" | status="error" [1h]))
```

Lines from before your change have no `error` field. They show up as a separate row with an empty `error`.
</details>

**Task 3: who was hit?** Change the query from Task 2 to count failed tool calls **by user**.
Is one user hit much more than the others? Why could `status-bot` be on top? (Hint: how often does it ask?)

## Stretch task

Ollama writes one plain-text access line (it starts with `[GIN]`) for every HTTP request it gets, model calls
included. Nobody reads them. They are only a small part of Ollama's lines; most of the rest is the model server's own output.

1. Count them in Explore:

   ```
   sum(count_over_time({app="ollama"} |= "[GIN]" [10m]))
   ```

2. Open `k8s/logging/alloy-values.yaml`. In `loki.process "pods"`, add a second `stage.drop` block below the
   first one. In Alloy strings, a backslash is written twice:

   ```
           stage.drop {
             expression = ".*\\[GIN\\].*"
           }
   ```

3. Apply it with `make logging`. Alloy reloads its config without a restart.
4. Wait 10 minutes and run the count again. You should see no result: no `[GIN]` line reached Loki in the window.
   Then put the file back with `git checkout k8s/logging/alloy-values.yaml` and run `make logging`.

Dropping noise in the collector is the cheapest way to cut log storage.

## Check your understanding

- Why are `user` and `session` fields inside the JSON line and not Loki labels?
- Give 2 reasons not to log the full prompt of a model call.
- `count_over_time({app="askdocs"} |= "error" [1h])` and the query from Task 2 can give different numbers. Why?
  (Hint: which lines contain the text `error`?)
- A metric (`askdocs_tool_calls_total`) and a log query can both count tool calls. Which one tells you **which user**
  had a failed call at 10:42? Which one is cheaper to keep for a year?

## If something goes wrong

| Problem | Fix |
|---|---|
| The data source **Loki** is missing in Explore | Run `make lab-2`, then `make logging`. The data source comes from `k8s/monitoring/values.yaml`. |
| Explore says **No logs found** | Check the time range and that the load is on (`make status` shows `loadgen` Running). Check that Alloy is Running: `kubectl -n logging get pods`. |
| `parse error` in Grafana | Check that the query starts with a stream selector in `{...}` and that each text value is in double quotes. |
| Query 5 of Part 3 shows nothing | No call failed yet in the window. Wait a few minutes, or set the time range to **Last 1 hour**. |
| After Task 1, no line has `"error"` | Did `make askdocs-redeploy` finish? Wait for a few new failed calls, about 1 in 10 `search_docs` calls. |
| `loki-0` is Pending or restarts | Docker needs more memory. Check with `docker stats --no-stream aiobs-control-plane`. |
| Alloy logs show `429` or `too many outstanding requests` | Loki is busy right after a start. Wait 1 minute. |

## Clean up / reset

- To go back to the start of this lab, put the starter code back and redeploy:

  ```bash
  git checkout apps/askdocs/app/tools.py
  make askdocs-redeploy
  ```

- `make lab-5` also resets the lab. It reinstalls Loki and Alloy with the settings from Git.
- Keep the cluster running for Lab 6. Loki and Alloy stay on. To stop the simulated users for now: `make load-off`.

## Reference values

Measured on 2026-12-08 at 21:27 (local time), with the standard load (`make load-on`: 5 users and the status bot)
running for more than 10 minutes, and the Lab 5 solution applied 13 minutes earlier. Loki had been running
for 40 minutes, so the `[1h]` windows hold about 40 minutes of logs. **Your numbers will differ**: they depend
on your CPU and on chance (the tool failures are random).

Run the LogQL in Grafana **Explore** with the **Loki** data source, query type **Instant**.

| Value | Result | Query | Window |
|---|---|---|---|
| Tool calls, by status | 111 `ok`, 13 `error` (10.5% failed) | `sum by (status) (count_over_time({app="askdocs"} \| json \| event="tool_call" [1h]))` | 1 hour |
| Failed tool calls, by tool and reason | `search_docs` / `index_timeout`: 4; `search_docs` with no `error` field (before the fix): 9 | `sum by (tool, error) (count_over_time({app="askdocs"} \| json \| event="tool_call" \| status="error" [1h]))` | 1 hour |
| Failed tool calls, by user | `status-bot` 4, `dina` 3, `eli` 3, `asha` 2, `ben` 1 | `sum by (user) (count_over_time({app="askdocs"} \| json \| event="tool_call" \| status="error" [1h]))` | 1 hour |
| `unknown_doc` failures | 0 (the model never called `get_doc`) | same query as the row above | 1 hour |
| Failed questions | 0 (a failed tool call does not fail the question: the model answers anyway or searches again) | `sum(count_over_time({app="askdocs"} \| json \| event="request" \| status="error" [1h]))` | 1 hour |
| AskDocs log lines, by event | 127 `request`, 251 `model_call`, 124 `tool_call` | `sum by (event) (count_over_time({app="askdocs"} \| json \| event=~".+" [1h]))` | 1 hour |
| Input tokens, by user, from the logs | `status-bot` 9,686; humans 2,124–3,281 | `sum by (user) (sum_over_time({app="askdocs"} \| json \| event="model_call" \| unwrap tokens_in [10m]))` | 10 min |
| Same, from the gateway metric (Prometheus) | `status-bot` 9,934; humans 2,178–3,365 | `sum by (end_user) (increase(litellm_input_tokens_metric_total[10m]))` | 10 min |
| p95 time of one model call, by model | `small` 13.9 s, `premium` 12.8 s | `quantile_over_time(0.95, {app="askdocs"} \| json \| event="model_call" \| unwrap duration_ms [10m]) by (model)` | 10 min |
| Log lines stored, by app | `ollama` 4,267; `loki` 377; `litellm` 188; `askdocs` 170; all others below 130 | `sort_desc(sum by (app) (count_over_time({namespace=~".+"}[10m])))` | 10 min |
| Ollama `[GIN]` access lines | 180 (one per HTTP request to Ollama, model calls included) | `sum(count_over_time({app="ollama"} \|= "[GIN]" [10m]))` | 10 min |
| AskDocs log size | 127 KB | `sum(bytes_over_time({app="askdocs"}[1h]))` | 1 hour |

In the table, `\|` is the pipe sign `|`. Type a plain `|` in Grafana.

Notes:
- The token numbers from the logs and from the gateway metric are close, but not equal. The metric's `increase()`
  estimates the change over the window. The log query adds up the exact lines in it.
- About 1 in 10 `search_docs` calls fails, as set by `TOOL_ERROR_RATE: "0.1"`. A failed call takes 2,000 ms.
- Memory: the kind node used 6.8 GB before the lab and 7.3–7.4 GB after 40 minutes of load
  (`docker stats --no-stream aiobs-control-plane`). The `logging` namespace itself peaked at 220 MB
  (Loki 108 MB, Alloy 69 MB). The rest of the change is the model server under load.
  PromQL: `sum by (namespace) (container_memory_working_set_bytes{container!=""})`.
