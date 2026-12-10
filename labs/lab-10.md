# Capstone: "The AI bill doubled overnight"

**Goal:** find the root cause of a cost incident. Use metrics, logs and traces together, then write a short
root-cause note with the evidence.
**Time:** about 75 minutes: 15 minutes of normal load, 20 minutes of "night", then about 40 minutes for the
investigation, the fix and the note.

## The story

You run AskDocs for Nimbus Cloud. In the evening the spend was normal. The next morning, Finance writes:

> "The AI bill for AskDocs doubled overnight. Nobody told us about new users. What happened?"

No cost alert woke you up. You have the tools of the earlier labs: the Grafana dashboards (Lab 4), PromQL (Lab 3),
LogQL (Lab 5), traces (Lab 6) and the gateway keys (Lab 9). Find the cause, fix it, and write it down.

## What you will use

```
make drill: "the night"  -->  something changes in the cluster. You do not know what.
                                        |
the next morning:                       v
  1. dashboards  (Grafana)    when did it start? how big is it? who and what?
  2. PromQL      (Prometheus) more questions, more calls, or bigger calls? which keys?
  3. LogQL       (Loki)       what changed inside the requests?
  4. one trace   (Tempo)      where in one question do the extra tokens go in?
  5. confirm     (kubectl)    what was deployed?
                                        |
                                        v
  fix (make lab-10-solution)  -->  root-cause note (labs/capstone-rca-template.md)
```

- A **root-cause note** (also called a post-incident review) is a short written record of an incident: what
  people saw, the cost, the timeline, the evidence, the cause, the fix and how to stop it next time.
- **Evidence** here means a query, its time window and its result. Another person can run it again.

Nothing new is installed in this lab. These parts are on:

| Part | On? | Why |
|---|---|---|
| AskDocs, LiteLLM with the gateway keys and its database, Ollama, the load generator | on | the app (Labs 1 and 9) |
| Prometheus, Grafana, Alertmanager and the alert receiver | on | metrics and alerts (Labs 2, 4 and 8) |
| Loki and Alloy | on | logs (Lab 5) |
| Tempo and the OpenTelemetry Collector | on | traces (Lab 6) |
| Langfuse | **off** | it needs about 1.7 GB more memory (Lab 7). The other 3 signals are enough. |

**Memory:** the same as Lab 9. The kind node used 8.7–9.3 GiB in our run (`docker stats --no-stream aiobs-control-plane`).

**Find each fact with a query.** Do not take it from `scripts/drill.sh`: the note needs evidence that another
person can run again.

## Start

```bash
make lab-10
```

This brings the cluster to the end of Lab 9 (with the Lab 9 solution), with the load on. It takes 8–15 minutes.
During it, Langfuse starts for a few minutes (the Lab 7 steps) and then stops again.

Open 2 more terminals and keep them running:

```bash
# Terminal 2: Prometheus on http://localhost:9090
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```

```bash
# Terminal 3: the answers of the simulated users
kubectl -n askdocs logs deploy/loadgen -f
```

**Wait 15 minutes.** This is the normal evening. It gives you a baseline: the normal values to compare with.

## Part 1: A normal evening

1. Print the normal values:

   ```bash
   make spend
   ```

   You should see 3 lines like these (ours):

   ```
   Spend per hour, pace of the last 10 minutes:  $0.145
   Input tokens per model call, last 10 minutes: 268
   Model calls per question, last 10 minutes:    1.72
   ```

2. In Prometheus (http://localhost:9090), run the spend per hour of each gateway key (the Lab 9 query):

   ```
   sum by (api_key_alias) (rate(litellm_spend_metric_total[10m])) * 3600
   ```

   Ours: each of the 5 users $0.021–0.029, `agent-status-bot` $0.016.

3. Run the spend of the last 15 minutes, for the extra-spend sum in the note (Part 8):

   ```
   sum(increase(litellm_spend_metric_total[15m]))
   ```

   Ours: $0.033.

4. Copy the 3 lines of `make spend`, the result of step 3, and the time, into a text file. Keep the 5 user lines
   of step 2 too. You need them for the note.

5. Start the night:

   ```bash
   make drill
   ```

   You should see:

   ```
   The night starts now (08:52). Keep the load on.
   Wait 20 minutes. Then it is 'the next morning': open labs/lab-10.md, Part 2.
   ```

**Wait 20 minutes.** Do not look at the dashboards yet. Then read on: it is the next morning.

## Part 2: The dashboards: when, how big, who

Open http://localhost:3000 (`admin` / `lab-admin`). Set the time range (top right) to **Last 1 hour** on each
dashboard.

1. Open the RED dashboard: http://localhost:3000/d/askdocs-red.

   An orange line marks a **deploy**: a change to a Deployment in the namespace `askdocs` (Lab 4). Hover over the
   small marker at its bottom to see the time. Write the time down: it is the first entry of your timeline.

   | Panel | What to look for |
   |---|---|
   | **Questions per minute** | Do more people ask? |
   | **Model calls per question** | Does the agent loop more often? |
   | **Duration: answer time p50 and p95** | Did answers get slower? |
   | **Errors: failed calls per minute** | Did anything fail? |

   Slower answers can make the Lab 8 latency SLO alert (`AskDocsLatencySLOBurn`) fire during the night. Ours fired
   in a second run, not in the first. It is a clue, not the cause: the answers are slower **because** of the cause.

2. Open the token dashboard: http://localhost:3000/d/askdocs-tokens.

   | Panel | What to look for |
   |---|---|
   | **Spend per hour (now)** | Compare it with your normal value from Part 1. |
   | **Input tokens per minute, by user** | Did all lines go up, or one? |
   | **Mean prompt size, by user** | Input tokens per model call. Did it change? For whom? |

**Task 1: write 4 facts.** From the 2 dashboards, write down: when it started, how much the spend per hour
changed, whether the number of questions changed, and who sends more tokens.

<details><summary>Our answer</summary>

- It started at the deploy marker, at 08:52. The spend rose over the next 10–15 minutes, then stayed high.
- Spend per hour: from $0.145 to $0.25 (about 1.7 times).
- Questions per minute went **down**, from 3.3 to 2.6. The p95 answer time went up, from 22 s to 102 s.
- All 5 users: their lines on **Mean prompt size, by user** went from about 270 to about 1,000.
  The `status-bot` line stayed flat at 281.

</details>

## Part 3: PromQL: more calls, or bigger calls?

The bill is tokens times price. The tokens can grow in 3 ways: more questions, more model calls per question, or
more tokens per model call. Check each one.

1. Run `make spend` again and compare it with Part 1. Ours, 21 minutes into the night:

   ```
   Spend per hour, pace of the last 10 minutes:  $0.253
   Input tokens per model call, last 10 minutes: 867
   Model calls per question, last 10 minutes:    1.68
   ```

   The model calls per question did not change (1.72 before). The input tokens per model call went up 3.2 times.

2. Is it more questions? In Prometheus:

   ```
   sum(rate(askdocs_requests_total[10m])) * 60
   ```

   This is questions per minute. Ours: 3.28 before, 2.56 now. Fewer questions, not more. Each user waits for
   the answer before the next question, and the answers got slower.

3. Is it input or output? The share of input tokens in all tokens:

   ```
   sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_total_tokens_metric_total[10m]))
   ```

   Ours: 0.90 before, 0.97 now. The extra tokens are input tokens: what AskDocs **sends** to the model.

**Task 2: who sends the bigger prompts?** Write a query for the input tokens per model call, **per gateway key**,
over the last 10 minutes. Start from the Lab 9 query (Lab 9, Part 2, step 6). Then answer: is it one user, all
users, or the status bot?

<details><summary>Answer</summary>

```
sum by (api_key_alias) (increase(litellm_input_tokens_metric_total[10m]))
/
sum by (api_key_alias) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m]))
```

Ours: the 5 users 947–1,098 (before: 240–279). `agent-status-bot` 281, the same as before.
All 5 people send bigger prompts. The status bot does not.

</details>

4. Think about what the 2 groups share. Every question, from a user or from the bot, gets the same system prompt
   and the same tool list. The bot's prompt did not grow. So the system prompt and the tool list did not grow.
   Something else is in the users' prompts. Metrics cannot tell you what. The logs can.

## Part 4: LogQL: what changed inside the requests?

In Grafana, go to **Explore**, pick the data source **Loki**, switch to **Code**, and set **Last 1 hour**.

1. The request lines of one user, short. Each line is one question:

   ```
   {app="askdocs"} | json | event="request" | user="asha" | line_format "{{.session}} in={{.tokens_in}} calls={{.model_calls}}"
   ```

   The newest line is at the top. Ours:

   ```
   asha in=1800 calls=2
   asha in=2017 calls=2
   asha in=2022 calls=2
   asha in=1642 calls=2
   asha in=1370 calls=2
   asha in=976 calls=2
   asha in=498 calls=2
   asha-1796786467011237005 in=578 calls=2
   asha-1796786340984231664 in=496 calls=2
   ```

   Read from the bottom up. 2 things change at the same moment:

   - The field `session` was a new ID for every question (`asha-1796...`). Now it is just `asha`, every time.
   - `in` (the input tokens of the question) grows with each question after that: 498, 976, 1,370 ... Then it
     stops growing at about 1,800–2,000.

   A session holds the chat history (Lab 9). One session per user means AskDocs now keeps each user's history.
   The status bot sends its own new session ID with every check (the Lab 9 fix), so it is not affected.

**Task 3: count the sessions.** Write a LogQL query that counts the different sessions of the 5 users in 10
minutes. Run it as **Instant** (**Options** > **Type**). Hint: count the lines `by (session)` first, then count
those results.

<details><summary>Answer</summary>

```
count(sum by (session) (count_over_time({app="askdocs"} | json | event="request" | user!="status-bot" [10m])))
```

Ours: 5 now (one per user). An instant query looks at the 10 minutes before the **end** of the time range. To
see the evening, open the time picker and set **To** to the time of `make drill` (for example
`2026-12-09 08:52:00`), then run it again. Ours: 24 (one per question).

</details>

2. Is it a retry loop? A tool that fails can make the model call it again. Then the model calls per question
   would go up, and they did not (Part 3, step 1). The failed tool calls (Lab 5) are also few:

   ```
   sum by (error) (count_over_time({app="askdocs"} | json | event="tool_call" | status="error" [10m]))
   ```

   Run it as **Instant**. Ours: 2 now, and 1–3 per 10 minutes in the evening. Rule it out.

3. The input tokens per user, from the logs (Lab 5, query 8). Run it as **Range** (a graph over the hour):

   ```
   sum by (user) (sum_over_time({app="askdocs"} | json | event="model_call" | unwrap tokens_in [10m]))
   ```

   Ours: each user about 2,000–2,800 tokens per 10 minutes before the deploy, then 5,500–8,000. The status bot
   stays at 2,000–2,800.

## Part 5: One trace: where do the extra tokens go in?

In **Explore**, pick the data source **Tempo**, click **TraceQL**, and set **Last 1 hour**.

1. Compare the input tokens per model call by release. Every AskDocs span carries the release as the resource
   attribute `service.version`. Run this TraceQL metrics query:

   ```
   { name = "chat small" } | avg_over_time(span.gen_ai.usage.input_tokens) by (resource.service.version)
   ```

   You should see 2 lines: `1.0.0` until the deploy, about 260–280, then `1.1.0`, which climbs to about 900.
   (Ours, in 5-minute steps: 259, 505, 754, 892.) A new release went out at night.

2. Find the questions of one user in the new release:

   ```
   { resource.service.version = "1.1.0" && span.gen_ai.conversation.id = "asha" }
   ```

   `gen_ai.conversation.id` is the session (Lab 6). It is `asha` on every trace.

3. Open a trace from 10 minutes or more after the deploy. Click the **first** `chat small` span and look at
   `gen_ai.usage.input_tokens`. Ours (09:07):

   ```
   POST /ask                         48.9 s
     invoke_agent AskDocs            48.9 s     gen_ai.conversation.id = asha
       step model                    30.5 s
         chat small                  30.5 s     gen_ai.usage.input_tokens = 1033
       step tools                     0 ms
         execute_tool search_docs     0 ms
       step model                    18.4 s
         chat small                  18.4 s     gen_ai.usage.input_tokens = 984
   ```

   The first model call happens **before** any tool runs. It has only the system prompt, the tool list, the
   chat history and the question. The status bot's call has the system prompt, the tools and a question, and no
   history: 281 tokens. The question is short. So about 750 of the 1,033 tokens are **chat history**: the user's
   earlier questions, tool results and answers, sent again with every model call.

4. Click **Related logs** on the trace (Lab 6). You see the log lines of this one question, with
   `"session": "asha"`. The metrics, the logs and the trace tell the same story.

**Task 4: before and after.** Find one trace of release `1.0.0` from the evening, and compare its first
`chat small` span with the one in step 3.

<details><summary>Answer</summary>

```
{ resource.service.version = "1.0.0" && span.gen_ai.conversation.id =~ "asha-.*" }
```

Ours (08:51): the first `chat small` had 275 input tokens, and `gen_ai.conversation.id` was a new ID,
`asha-1796786467011237005`. In release `1.1.0`: 1,033 tokens, and the ID is `asha`.

</details>

## Part 6: Confirm: what was deployed?

Now you have a cause to check: release 1.1.0 keeps each user's chat history. Check it against the change itself.

1. The release history of AskDocs:

   ```bash
   kubectl -n askdocs rollout history deploy/askdocs | tail -2
   ```

   You should see the newest revision with its change cause, for example `164       release 1.1.0`. (The
   revision number depends on how often AskDocs restarted before.)

2. The settings of the running release:

   ```bash
   kubectl -n askdocs set env deploy/askdocs --list | grep -E 'FOLLOW_UP_TURNS|TOOL_ERROR_RATE|OTEL_RESOURCE'
   ```

   You should see:

   ```
   TOOL_ERROR_RATE=0.02
   FOLLOW_UP_TURNS=4
   OTEL_RESOURCE_ATTRIBUTES=service.version=1.1.0
   ```

   In `k8s/base/30-askdocs.yaml` (release 1.0.0) they are `"0.1"`, `"0"` and `service.version=1.0.0`.

3. Read what the setting does: `grep -n -B2 'FOLLOW_UP_TURNS =' apps/askdocs/app/main.py`. With follow-ups on,
   AskDocs keeps the last 4 questions of each user, with their tool calls and answers. It sends them again with
   every model call, so a user can ask "and on the Team plan?".

The release had 2 changes. The data shows which one cost the money:

| Change in 1.1.0 | Effect in the data | Cause of the bill? |
|---|---|---|
| `TOOL_ERROR_RATE` 0.1 to 0.02 (fewer docs index timeouts) | few failed tool calls before and after; model calls per question the same (Parts 3 and 4) | no |
| `FOLLOW_UP_TURNS` 0 to 4 (follow-up questions) | one session per user; about 3.2 times the input tokens per call; users only (Parts 3–5) | **yes** |

## Part 7: Fix it and watch the spend return

The quickest safe fix is a rollback: go back to release 1.0.0. A better feature can come later (see Prevention
in the note).

1. Right before (or right after) the rollback, measure the spend of the whole night. In Prometheus, run this,
   with `NN` = the minutes since `make drill` (ours: 31):

   ```
   sum(increase(litellm_spend_metric_total[NNm]))
   ```

   Write the result, the query and the time down. You need them for the Impact part of the note (Part 8).
   Ours: $0.108 at 09:23.

2. Roll back:

   ```bash
   make lab-10-solution
   ```

   You should see `AskDocs runs release 1.0.0 (...)` and the 3 lines of `make spend`. The numbers are still
   high: they are the pace of the last 10 minutes, mostly before the fix.

3. **Wait 15 minutes.** Slow questions from the night still finish in the first minutes after the rollback, and
   they count in the 10-minute window. Then run `make spend` again. Ours, 16 minutes after the rollback:

   ```
   Spend per hour, pace of the last 10 minutes:  $0.136
   Input tokens per model call, last 10 minutes: 267
   Model calls per question, last 10 minutes:    1.72
   ```

   The spend per hour is back at the normal level of Part 1. In Terminal 3, `in=` is back at 400–600 per
   question. On the RED dashboard, a second deploy marker shows the rollback. On the token dashboard, the users'
   lines on **Mean prompt size, by user** step down to about 270 again.

## Part 8: Write the root-cause note

**Task 5.** Copy the template and fill it in with your own numbers and queries:

```bash
cp labs/capstone-rca-template.md my-rca.md
```

Keep it to 1 page. Each claim in it needs a query, its time window and its result. Work out the extra spend:
(spend of the night, Part 7 step 1) − (normal spend of the same minutes: the 15-minute spend of Part 1, step 3,
× minutes of the night / 15). Ours: the night was 31 minutes (08:52 to the rollback at 09:23) and cost $0.108.
At the evening pace, $0.033 × 31 / 15 = $0.067. So the incident cost about $0.04 extra.

Missed the spend query at the rollback? In Prometheus, on the **Table** tab, set the **Evaluation time** to the
time of your rollback, and run `sum(increase(litellm_spend_metric_total[NNm]))` again.

Our note, with our numbers: `labs/solutions/lab-10/rca.md`. Read it **after** you have written yours.

## Stretch task

No alert fired. The Lab 8 cost alerts look for a fast spike (`CostSpike`: the last 5 minutes cost 2 times the
last hour), a big daily forecast (`DailyBudgetForecast`: above $15 per day) or a fast token burn
(`TokenBurnRateHigh`: the 1-hour and 5-minute burn rates both above 1; our 1-hour burn rate peaked at 0.71).
A slow step to 2 times a small bill hits none of the three.

Write an alert expression that is true when the mean prompt size of a gateway key is above 2 times its normal
value. Take the normal value from Part 1 (ours: about 270, so the threshold is 600). Test it in Prometheus on the
**Graph** tab with a range of 1 hour: it should be true during the night and false in the evening.

<details><summary>One answer</summary>

```
sum by (api_key_alias) (increase(litellm_input_tokens_metric_total[10m]))
/
sum by (api_key_alias) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m]))
> 600
```

Ours: false from 08:45 to 09:01, true for all 5 users from 09:02 (10 minutes after the release) until the
rollback. Never true for `agent-status-bot`.

The full rule, a recording rule plus the alert `PromptSizeHigh` with `for: 10m`, is in
`labs/solutions/lab-10/prompt-size-alert.yaml`. Install it with
`kubectl apply -f labs/solutions/lab-10/prompt-size-alert.yaml`. Run the drill again (`make drill`): after about
20 minutes the alert fires, and the alert receiver prints it (Lab 8). Remove it with `kubectl delete -f` and the
same file.

</details>

## Check your understanding

- The bill almost doubled, but the number of questions went down. How is that possible?
- Why did the status bot's prompt size help you rule out the system prompt?
- Which signal told you **when**? Which told you **who**? Which told you **what** was in the extra tokens?
- The release had 2 changes. How did you show that the tool change was not the cause?
- Why did no Lab 8 cost alert fire? What would you alert on instead?
- The fix was a rollback. How could the follow-up feature come back without doubling the bill?
- Why did Langfuse (Lab 7) not need to be on to find the cause? What would it have shown you?

## If something goes wrong

| Problem | Fix |
|---|---|
| `make lab-10` stops at `Waiting for deployment "litellm" rollout to finish` | See Lab 9: LiteLLM creates its tables on the first start. If the pod is `OOMKilled`, Docker needs more memory. |
| The Lab 8 alert `AskDocsLatencySLOBurn` fires during the night | Expected on some laptops: longer prompts make the answers slower. Keep it in your timeline as a clue. |
| `make spend` prints `-` or an error | Prometheus has no data yet. Wait 2 minutes. Check that the load is on: `make status` shows a `loadgen-...` pod. |
| No orange deploy marker | The marker is on the RED dashboard (`/d/askdocs-red`), not on the token dashboard. Set **Last 1 hour**, and check the **Deploys** switch at the top of the dashboard. |
| The spend did not go up after 20 minutes | Check `make status`: the `loadgen` pod must be `Running`. Then check Terminal 3: `in=` should grow above 1,000 for the users. |
| The LogQL query shows `session` with an ID on new lines | The night has not started, or `make drill` failed. Run `make drill` again. |
| The TraceQL metrics query shows only `nil` | Traces from before Lab 10 have no `service.version`. Use **Last 1 hour**, after `make lab-10` ran. |
| **Related logs** shows nothing | The log line and the trace need the same time range. Widen the range in the Loki pane. |
| A slower laptop: the users' `in=` grows, but the spend grows less | Longer prompts make each answer slower, so the users ask fewer questions. The tokens per call still show the cause. |

## Clean up / reset

- `make lab-10-solution` ends the night: AskDocs goes back to release 1.0.0.
- `make lab-10` also starts from release 1.0.0. Run it, then wait 15 minutes, to do the drill again.
- To delete everything: `make clean` (deletes the kind cluster).

## Reference values

Measured on 2026-12-09 (local time, IST = UTC + 5:30), with the standard load (`make load-on`: 5 users and the
status bot) running the whole time, Langfuse off, Loki, Alloy, Tempo and Alertmanager on. `make drill` ran at
08:52:13 and `make lab-10-solution` at 09:23:21. A second drill (09:35–09:54) tested the stretch alert and the
rollback; its "after" values were measured at 10:10. **Your numbers will differ**: they depend on your CPU.

PromQL: Prometheus **Query** page, or `make spend`. LogQL and TraceQL: Grafana **Explore**.

| Value | Evening (08:52) | Night (09:13) | After the rollback (10:10) | Query or command |
|---|---|---|---|---|
| Spend per hour, pace of 10 min | $0.145 | $0.253 (1.7 times) | $0.136 | `make spend` (`sum(rate(litellm_spend_metric_total[10m])) * 3600`) |
| Input tokens per model call | 268 | 867 | 267 | `make spend` |
| Model calls per question | 1.72 | 1.68 | 1.72 | `make spend` |
| Questions per minute | 3.28 | 2.56 | 3.28 | `sum(rate(askdocs_requests_total[10m])) * 60` |
| Input tokens per minute | 1,529 | 3,645 | 1,450 | `sum(rate(litellm_input_tokens_metric_total[10m])) * 60` |
| Input share of all tokens | 0.90 | 0.97 | 0.90 | `sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_total_tokens_metric_total[10m]))` |
| p95 answer time | 22 s | 102 s | 16 s | `max(job:askdocs_request_duration_seconds:p95_5m)` |
| Input tokens per model call, per key | users 240–279; `agent-status-bot` 281 | users 947–1,098; `agent-status-bot` 281 | users 249–277; `agent-status-bot` 281 | Task 2 query |
| Spend per hour, per key | users $0.021–0.029; `agent-status-bot` $0.016 | users $0.040–0.059; `agent-status-bot` $0.014 | users $0.019–0.030; `agent-status-bot` $0.016 | `sum by (api_key_alias) (rate(litellm_spend_metric_total[10m])) * 3600` |
| Sessions of the 5 users in 10 min | 24 | 5 | - | Task 3 query (LogQL, Instant) |
| Failed tool calls in 10 min | 1–3 (`index_timeout`, `unknown_doc`) | 2 (`unknown_doc`) | - | `sum by (error) (count_over_time({app="askdocs"} \| json \| event="tool_call" \| status="error" [10m]))` |

More values from the night:

| Value | Result | Query or command | Window |
|---|---|---|---|
| Spend per hour, 5-minute pace | 08:57 $0.070 (AskDocs restarting), 09:02 $0.197, 09:07 $0.287, 09:12 $0.219, 09:17 $0.242, 09:22 $0.220 | `sum(rate(litellm_spend_metric_total[5m])) * 3600` | 08:52–09:23 |
| Spend of the night | $0.108 in 31 minutes; at the evening pace ($0.033 in 15 minutes) it would be $0.067, so $0.04 extra | `sum(increase(litellm_spend_metric_total[31m]))` at 09:23:21; `sum(increase(litellm_spend_metric_total[15m]))` at 08:52 | 08:52–09:23 |
| `asha`, input tokens per question | evening 422–578 with a new session each time; night 498, 976, 1,370, 1,642, 2,022, 2,017, 1,800 with session `asha` | Part 4, step 1 (LogQL) | Last 1 hour at 09:13 |
| Input tokens per 10 min, per user, from the logs | users 2,000–2,800 before, 5,500–8,000 after 09:05; `status-bot` 2,000–2,800 the whole time | Part 4, step 3 (LogQL, Range) | 08:50–09:20 |
| Mean input tokens of `chat small` spans, by release (5-minute steps) | `1.0.0` 258–277; `1.1.0` 259, 505, 754, 892 | `{ name = "chat small" } \| avg_over_time(span.gen_ai.usage.input_tokens) by (resource.service.version)` (TraceQL) | 08:40–09:13 |
| One trace, release 1.1.0 (`asha`, 09:07:57) | 48.9 s; first `chat small` 1,033 input tokens (30.5 s), second 984 (18.4 s) | Part 5, step 2 (TraceQL) | 09:07 |
| One trace, release 1.0.0 (`asha`, 08:51) | 10.9 s; first `chat small` 275 input tokens (2.0 s), second 303 (8.9 s) | Task 4 (TraceQL) | 08:51 |
| Alerts during the night | none (only `Watchdog`) | `ALERTS` | 09:13 and 09:23 |
| Stretch expression true (`> 600`) | all 5 users from 09:02 until the rollback; never `agent-status-bot`; false 08:45–09:01 | stretch answer, Graph tab | 08:36–09:24 |
| Stretch alert `PromptSizeHigh` (second drill) | firing at 09:53:27, 18 minutes after `make drill` (09:35); the alert receiver printed it | `kubectl -n monitoring logs deploy/alert-receiver` | 09:35–09:54 |
| `make lab-10` | 12 minutes the first time, 7.5 minutes when run again | `time make lab-10` | 07:26–07:46 |

Notes:
- Memory (`docker stats --no-stream aiobs-control-plane`): 8.67–9.33 GiB during the lab (9.33 GiB right after
  `make lab-10`, while Langfuse was stopping). By namespace at 10:10 (PromQL
  `sum by (namespace) (container_memory_working_set_bytes{container!=""})`): `askdocs` 5.2 GB, `monitoring` 1.1 GB,
  `kube-system` 1.1 GB, `tracing` 0.26 GB, `logging` 0.14 GB.
- The bill rose 1.7 times, while the input tokens per call rose 3.2 times. Longer prompts made each answer slower
  on the laptop CPU, so the users asked fewer questions, and output tokens per minute fell (173 to 113).
  On a faster machine the bill rises more; on a slower one, less.
- Between 09:30 and 10:00 other work on our laptop made every answer slow (up to 166 s for one question). The
  10:10 values are from after that.
