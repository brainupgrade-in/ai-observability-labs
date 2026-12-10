# Lab 7: LLM tracing with Langfuse

**Goal:** run Langfuse on the cluster, follow one agent run with its prompts, outputs and cost, score the
answers, and compare two prompt versions by cost and score.
**Time:** about 50 minutes, plus 10 minutes of load before you start, plus 15 minutes for the prompt comparison.

## What you will build

```
AskDocs --spans (OTLP)--> OpenTelemetry Collector --+-- pipeline "traces": text removed ---------> Tempo
   |                                                 +-- pipeline "traces/langfuse": AI spans only -> Langfuse
   |                                                                                                   ^
   +-- reads the system prompt by label ("production", "candidate") -------- Langfuse public API ------+
   +-- sends a score for each answer ("cites_doc" = 0 or 1) ---------------- Langfuse public API ------+
```

- **Langfuse** is an open source tool for LLM apps. It shows each agent run with the full prompt, the answer,
  the tokens and the cost of every model call. It also stores **scores** and **prompt versions**.
- A **score** is a number or a yes/no that says how good an answer is. A program can add it (an **eval**),
  or a person can add it in the UI (an **annotation**).
- **Prompt management** keeps each version of a prompt in Langfuse. The app asks for a prompt by **label**,
  for example `production`. You change the prompt in Langfuse, not in the code.

New in this lab, all in the namespace `langfuse`:

| Pod | What it is | Installed by |
|---|---|---|
| `langfuse-web` | The UI and the API. It receives the spans and puts them in a queue. | Helm chart `langfuse/langfuse` 2.4.0, image `langfuse/langfuse:4.94.0` |
| `langfuse-worker` | Takes spans from the queue, works out the cost and writes them to ClickHouse | same chart, image `langfuse/langfuse-worker:4.94.0` |
| `langfuse-postgresql-0` | Postgres: users, API keys, prompts, model prices | same chart, image `postgres:18.3` |
| `langfuse-redis-...` | Valkey (a Redis-compatible store): the queue between web and worker | same chart, image `valkey/valkey:8.0` |
| `clickhouse-0` | ClickHouse, a column database: traces, observations and scores | `k8s/langfuse/clickhouse.yaml`, image `clickhouse/clickhouse-server:26.8.36.3` |
| `seaweedfs-0` | SeaweedFS, S3-compatible storage: each incoming batch of spans is kept here first | `k8s/langfuse/seaweedfs.yaml`, image `chrislusf/seaweedfs:4.23` |

The settings are in `k8s/langfuse/values.yaml`. Every size is far below Langfuse's production minimums.
It is enough for one laptop.

**Memory:** Langfuse needs about 1.7 GB. To make room, `make lab-7` stops Loki and Alloy (Lab 5). This lab does
not use logs. Every other `make lab-N` stops Langfuse again, and `make lab-5` and later start Loki and Alloy again.

The Langfuse code in AskDocs has been there since Lab 1, but it was off. `LANGFUSE_HOST` is empty in
`k8s/base/30-askdocs.yaml`. `make lab-7` sets it.

## Start

```bash
make lab-7
```

This brings the cluster to the end of Lab 6 (load on). Then it installs Langfuse, sends a copy of every span to
it, and turns Langfuse on in AskDocs. The first time takes 5–10 minutes (it downloads about 1 GB of images).

`make lab-7` also creates, with random values, the Langfuse project API keys and the database passwords.
They are in Kubernetes Secrets, not in Git. It creates one login for you: `admin@example.com` with the
lab-only password `lab-admin`.

Open the Langfuse UI in a **second terminal** and keep it running:

```bash
kubectl -n langfuse port-forward svc/langfuse-web 3001:3000
```

Open http://localhost:3001 and log in (`admin@example.com` / `lab-admin`). Port 3000 is Grafana, as before.

**Wait 10 minutes** so there are traces to look at.

## Part 1: Langfuse on Kubernetes

1. Check the pods:

   ```bash
   kubectl -n langfuse get pods
   ```

   You should see 6 pods, all `Running` and `1/1`:

   ```
   NAME                               READY   STATUS    RESTARTS      AGE
   clickhouse-0                       1/1     Running   0             12m
   langfuse-postgresql-0              1/1     Running   0             12m
   langfuse-redis-6754bc86f7-sb8tg    1/1     Running   0             12m
   langfuse-web-7fb5f98dc8-q9gcl      1/1     Running   2 (12m ago)   12m
   langfuse-worker-7b6698f5d8-8nz6r   1/1     Running   0             12m
   seaweedfs-0                        1/1     Running   0             12m
   ```

   `langfuse-web` often restarts 1–3 times at the start. It waits for Postgres, which starts at the same time.

2. Open `k8s/langfuse/values.yaml` and find these settings:

   | Setting | What it does |
   |---|---|
   | `langfuse.web.image`, `langfuse.worker.image` | Pinned images from Docker Hub |
   | `clickhouse.deploy: false`, `clickhouse.host: clickhouse` | Use our own small ClickHouse pod. The chart's own ClickHouse needs an operator and 3 extra "Keeper" pods. |
   | `clickhouse.cluster.enabled: false` | One ClickHouse server, not a cluster |
   | `s3.deploy: false`, `s3.endpoint` | Use our own SeaweedFS pod |
   | `LANGFUSE_INIT_*` in `additionalEnv` | **Headless initialisation**: create the organisation, the project `AskDocs`, the first user and the project API keys at start, with no clicks |
   | `signUpDisabled: true` | Nobody else can create an account |

3. Langfuse keeps the same made-up prices as the gateway. `make lab-7` added 2 **model definitions** through
   the Langfuse API: `small` ($1 per 1M input tokens, $5 per 1M output tokens) and `premium` ($3 and $15).
   In the UI, open **Settings** (bottom left) > **Model Definitions**. The 2 rows at the top, with
   **Maintainer** `Project`, are ours. Langfuse uses these prices to work out the cost of each model call.

## Part 2: How the spans get to Langfuse

AskDocs does not talk to Langfuse to send spans. It sends each span once, to the Collector, as in Lab 6.
The Collector sends one copy to Tempo and one to Langfuse. Langfuse accepts OpenTelemetry (OTLP over HTTP).

1. Open `k8s/langfuse/collector-values.yaml`. `make lab-7` installs the Collector with this file **on top of**
   `k8s/tracing/collector-values.yaml`. It adds:

   | Part | Name | What it does |
   |---|---|---|
   | processor | `transform/drop-text` | In the Tempo copy: deletes the prompt and the answer text (`langfuse.observation.input` and `.output`) |
   | processor | `filter/ai-spans` | In the Langfuse copy: keeps only the spans AskDocs makes itself (the agent, steps, model calls, tool calls). Drops the HTTP spans `POST /ask` and `POST`. |
   | processor | `transform/agent-root` | In the Langfuse copy: makes the `invoke_agent AskDocs` span the top of the tree |
   | exporter | `otlp_http/langfuse` | Sends to `http://langfuse-web.langfuse.svc:3000/api/public/otel`, with the project API keys |
   | pipeline | `traces/langfuse` | A second pipeline from the same `otlp` receiver |

2. Both pipelines send spans. Open Prometheus as in Lab 2
   (`kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090`) and run:

   ```
   sum by (exporter) (rate(otelcol_exporter_sent_spans[5m])) * 60
   ```

   You should see 3 lines: `otlp_grpc/tempo`, `debug` and `otlp_http/langfuse`. Langfuse gets fewer spans
   per minute than Tempo, because the HTTP spans are dropped.

3. Langfuse reads span attributes with names that start with `langfuse.`. AskDocs sets them only when
   Langfuse is on. Look for `langfuse` in `apps/askdocs/app/agent.py` and `main.py`:

   | Attribute | On which span | Shown in Langfuse as |
   |---|---|---|
   | `langfuse.observation.input`, `langfuse.observation.output` | agent run, model calls, tool step | the **Input** and **Output** of each step: the full prompt, the answer |
   | `langfuse.observation.prompt.name`, `.version` | model calls | the **prompt version** used by this call |
   | `langfuse.trace.name`, `langfuse.trace.tags` | agent run | the trace name `AskDocs` and a tag such as `prompt-v1` |
   | `gen_ai.request.model`, `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens` | model calls | the model, the tokens, and with the model prices: the **cost** |
   | `user.id`, `gen_ai.conversation.id` | agent run | the **user** and the **session** |

   The `gen_ai.*` attributes are the ones from Lab 6. Langfuse understands them too.

4. The prompt and the answer can hold personal data. Here, Langfuse is the one place that keeps them.
   Tempo does not get them, and the logs (Lab 5) never had them.

## Part 3: Trace an agent run

1. In Langfuse, click **Tracing** (left menu). The table has one row per **observation**: Langfuse's name for a
   span. In the **Filters** panel, under **Is Root Observation**, click the word **True**. Now there is one row
   per question, named `invoke_agent AskDocs`, with the question as **Input** and the answer as **Output**.
   (The **Cost** column stays empty on these rows. Cost belongs to the model calls inside.)

2. Click a row whose user is not `status-bot` (see the **Metadata** column, or open it and look at the header).
   The trace opens. The **Tree** on the left shows the agent run:

   ```
   invoke_agent AskDocs   8.19s
     step model           1.58s
       chat small         1.58s   $0.000336
     step tools           0.00s
       search_docs
     step model           6.59s
       chat small         6.59s   $0.000567
   ```

   The header shows the total time, the total cost (rounded, `$0.001`), the tokens, the user and the tag
   `prompt-v1`. The icons show the **type** of each observation: agent, span, **generation** (a model call)
   and **tool**. On the right you see the question (**Input**) and the answer (**Output**).

3. Click the first `chat small`. **Preview** shows the full prompt the model read: the **System** prompt and the
   **User** question. **Assistant** is the model's reply: a request to call `search_docs`, with its `query`.
   The header shows the model `small` and the link `prompt: askdocs-system - v1`. Part 5 uses it.

4. Check the cost yourself. Point at the token count in the header (for example `284 tokens`): it splits into
   input and output, for example 271 and 13. The tree shows the cost of this call: $0.000336.
   271 × $0.000001 + 13 × $0.000005 = $0.000336. It is the lab price from Part 1.

5. Click `step tools`. Langfuse shows the tool call the model asked for (`search_docs`, **Arguments**:
   `query`) and its **Response**: what `search_docs` returned, the doc names and a preview of each doc.

6. Click the second `chat small`. Its prompt now also holds the tool call and its **Response**. The last
   **Assistant** block is the answer.

7. Open the same trace in Tempo. Copy the trace ID from the top of the Langfuse page (32 hex characters).
   In Grafana (http://localhost:3000) > **Explore** > **Tempo** > **TraceQL**, paste it and run.
   You see the same question, with the same trace ID, but with more spans (`POST /ask`, `POST`) and **without**
   the prompt and answer text.

   | Question | Use |
   |---|---|
   | What did the model read and write? What did it cost? | Langfuse |
   | Is the answer good? Which prompt version did better? | Langfuse (scores, prompt versions) |
   | Where did the time go: HTTP, gateway, model, tool? | Tempo (all spans, also from other services) |
   | Which questions were slow, from a metric? | Tempo (exemplars from Prometheus, Lab 6) |

## Part 4: Scores

A score marks an answer as good or bad. You add one automatic score and one manual score.

**Task 1: write a simple eval that checks whether the answer names its source doc.**

1. Open `apps/askdocs/app/evals.py`. Find the comment `Lab 7, task 1` in the function `cites_doc`.
2. Replace `return None` with code that returns `1` if the answer contains a doc name in square brackets
   (`[billing]`, `[regions]`, `[support]` or `[api-limits]`), and `0` if not. `doc_names` holds the 4 names
   without brackets. Make the check ignore upper and lower case. One way, with the same indent as the comment
   (4 spaces):

   ```python
   text = answer.lower()
   return 1 if any(f"[{name}]" in text for name in doc_names) else 0
   ```

   `main.py` already calls `cites_doc` after each answer. It sends the result to Langfuse as the score
   `cites_doc`, with the trace ID (`langfuse_api.send_score`).

3. Rebuild and redeploy:

   ```bash
   make askdocs-redeploy
   ```

4. Wait 3 minutes. In **Tracing**, open a new `invoke_agent AskDocs` trace. The header now shows
   `cites_doc: 0.00`, and the **Scores** tab (next to **Metadata**) lists it. The prompt (version 1) does not
   ask the model to name its source, so almost every answer gets 0.

Stuck? Run `make lab-7-solution`. It copies the solution from `labs/solutions/lab-07/`, redeploys, and also
creates prompt version 2 (Task 2).

**A manual score (annotation).**

5. Open a trace whose answer you can check against the docs in `apps/askdocs/docs/`. For example, the
   question `Can I get a refund?`. `billing.md` says only: refunds are possible within 14 days of a payment,
   and you ask support for one. If the answer adds facts that are not in the doc (for example "5-7 business
   days"), it is not correct.
6. Click **Annotate** (top right of the trace). Click **Add score** > **Add score config**. Set **Name** to
   `correct` and **Data type** to `BOOLEAN`. Click **Submit**. (A **score config** defines a score once, for the
   whole project. If `correct` is already in the **Add score** list, just pick it.)
7. Under `correct`, click **True** or **False**. Langfuse saves it at once. The **Scores** tab of the trace now
   shows 2 scores: `cites_doc` (source `API`) and `correct` (source `ANNOTATION`).

**Filter good and bad answers.**

8. In **Tracing**, click **True** under **Is Root Observation** (as in Part 3), so there is one row per answer.
   Click the search bar, type `scores.cites_doc:1` and press Enter. Only answers with `cites_doc` = 1 stay.
   (Before Part 5 there may be none.) Try `scores.cites_doc:0`. To remove the search, clear the search bar
   and press Enter.

## Part 5: Compare two prompt versions by cost and score

AskDocs reads its system prompt from Langfuse, by label (`apps/askdocs/app/langfuse_api.py`):

- One-off questions (the 5 users) use the version with the label **`production`**. If a version has the label
  **`candidate`**, half of them use it instead (`PROMPT_CANDIDATE_SHARE: "0.5"` in `k8s/base/30-askdocs.yaml`).
- The status bot keeps the prompt built into the code (tag `prompt-builtin`). Its long chat history and its
  `premium` model would make the two versions hard to compare.

So when you add a `candidate` version, you run an **A/B test**: two versions side by side, on the same traffic.

**Task 2: create prompt version 2 and give it the label `candidate`.**

1. Click **Prompts** (left menu) > `askdocs-system`. Version 1 has the label `production`.
2. Click **New version**. Change the text to this (one new sentence, before the last one):

   ```
   You are AskDocs, the help assistant for Nimbus Cloud. Always use the search_docs tool before you answer. Answer in 3 sentences or fewer, using only facts from the docs. End the answer with the name of the doc you used, in square brackets, for example [billing]. If the docs do not have the answer, say so.
   ```

   Leave **Set the "production" label** off. As **Commit message**, type `v2: name the source doc in square brackets`.
   Click **Save new prompt version**.
3. Version 2 now has the label `latest`, and it is selected. Click **Add label** (next to its title, at the
   top). Under **Custom labels**, type `candidate` and click **Create a new label: candidate**. Click **Save**.
   Version 2 now has the labels `latest` and `candidate`.
4. Within 30 seconds AskDocs sees the new label. In **Tracing**, new user questions have the tag `prompt-v2` or
   `prompt-v1`.

Stuck? `make lab-7-solution` creates the same version 2 with the label `candidate`.

**Wait 15 minutes** so each version answers about 10–20 questions.

5. Open **Prompts** > `askdocs-system` > **Metrics**. One row per version:

   | Column | Meaning |
   |---|---|
   | **Median latency** | time of one model call |
   | **Median input tokens**, **Median output tokens** | tokens of one model call |
   | **Median cost** | cost of one model call |
   | **Generations count** | model calls that used this version |
   | **# cites_doc (api) · Trace** | average `cites_doc` score of the traces: the share of answers that name their doc |

6. Answer:
   - Which version names its source more often? By how much?
   - Which version costs more per model call? Why? (Hint: compare the input tokens. The prompt is sent again
     on every call. Then compare the output tokens of the answers: an output token costs 5 times as much.)
   - Is the higher score worth the higher cost? What else would you check before you move the `production`
     label to version 2? (Hint: Part 4, the `correct` score.)

<details><summary>What we found</summary>

Our run (the one in Lecture 7.6): version 2 got the label `candidate` at 04:47 and we pinned the **Metrics** tab
to the next 20 minutes (04:47–05:07).

| Version | Questions | `cites_doc` (share of answers) | Median input tokens per call | Median output tokens per call | Median answer tokens (last call) | Median cost per call | Cost per question |
|---|---|---|---|---|---|---|---|
| 1 (`production`) | 15 | 0.00 | 273 | 16 | 61 | $0.000359 | $0.000879 |
| 2 (`candidate`) | 30 | 0.57 | 292 | 32 | 71 | $0.000421 | $0.000959 |

Version 2 named its doc in 17 of its 30 answers (0.57). Version 1 never did. Version 2 cost about 9% more per
question. Where does the extra cost come from? Each question makes 2 model calls:

- Input: the prompt is one sentence longer, and it is sent again on every call. 2 calls × 19 tokens × $1 per 1M
  = $0.000038.
- Output: the answers end with the doc name, so they are about 10 tokens longer. 10 tokens × $5 per 1M = $0.00005.

So a bit more than half of the extra cost came from the longer answers, because an output token costs 5 times as
much. (The median output tokens per call, 16 against 32, is not the answer length: half of the calls are short
tool-call steps.) Longer answers also take longer on a CPU: the median model call took 6.7 s against 4.2 s.

Is it worth it? Naming the doc is only a sign of a good answer, not proof. In our run, version 2 answered the
refund question 3 times: all 3 named `[billing]`, and none gave the 14-day rule. Before you move `production`,
check a sample of version 2 answers by hand with the `correct` score. Also, 15 and 30 questions are small
samples: let the test run longer for a real decision.

The questions per version are not equal (15 and 30): each question picks a version at random.
</details>

## Stretch task

Make version 2 the new default, with no code change and no redeploy.

1. On **Prompts** > `askdocs-system`, select version 2, click **Add label**, and under **Promote to
   production?** pick `production`. Click **Save**. Langfuse moves the label from version 1 to version 2.
2. Wait 1 minute. In **Tracing**, every new user question now has the tag `prompt-v2`.
3. To undo it, give version 1 the label `production` again.

This is the point of prompt labels: you roll a prompt forward and back like a release, and Langfuse records
which version each answer used.

## Check your understanding

- Name 2 things Langfuse shows for a model call that Tempo does not show in this lab.
- AskDocs sends each span once. How does it reach both Tempo and Langfuse?
- Why does the Collector delete `langfuse.observation.input` from the Tempo copy?
- How does Langfuse know the cost of a call to the model `small`?
- What is the difference between the scores `cites_doc` and `correct`? When would you use each?
- Version 2 scores higher but costs more. Which numbers from this lab would you show your team before you switch?

## If something goes wrong

| Problem | Fix |
|---|---|
| `make lab-7` stops at `Waiting for 1 pods to be ready` | Check `kubectl -n langfuse get pods`. If a pod is `Pending` or `OOMKilled`, Docker needs more memory. Check `docker stats --no-stream aiobs-control-plane`. |
| `langfuse-web` shows `CrashLoopBackOff` | Read the log: `kubectl -n langfuse logs deploy/langfuse-web --tail=30`. `Can't reach database server` at the start is normal; it goes away when Postgres is up. |
| http://localhost:3001 does not open | Start the port-forward again (Start step). It stops when Langfuse restarts. |
| The login page says the password is wrong | Use `admin@example.com` / `lab-admin`. The user is created when `langfuse-web` starts the first time. |
| No traces in **Tracing** | Check the time range (top right). Check that AskDocs has Langfuse on: `kubectl -n askdocs get deploy askdocs -o yaml \| grep -A1 LANGFUSE_HOST` shows the Langfuse address. If not, run `make langfuse`. |
| Prometheus has no `otlp_http/langfuse` line, or `otelcol_exporter_send_failed_spans` grows | The Collector cannot reach Langfuse. Run `make langfuse` again. |
| A generation has tokens but no cost | The model name has no price. Check **Settings** > **Model Definitions** for `small` and `premium`. Run `make langfuse` to add them. |
| No `cites_doc` scores | The trace is from before Task 1, or `cites_doc` still returns `None`. Check `apps/askdocs/app/evals.py` and run `make askdocs-redeploy`. |
| No `prompt-v2` traces | Version 2 needs the label `candidate` (not only `latest`). Check the labels on **Prompts** > `askdocs-system`. |

## Clean up / reset

- To go back to the start of this lab, put the starter code back, redeploy, and reset the prompt
  (`make lab-7` deletes every version of `askdocs-system` and creates version 1 again):

  ```bash
  git checkout apps/askdocs/app/evals.py
  make lab-7
  ```

- To free the memory, stop Langfuse: `make langfuse-off`. Its data stays on disk; `make langfuse` starts it
  again. Then start Loki and Alloy again: `make logging`.
- Every other `make lab-N` stops Langfuse for you.

## Reference values

Measured on 2026-12-08/09 (local time), with the standard load (`make load-on`: 5 users and the status bot)
running the whole time. `make lab-7` finished at 23:48, the Task 1 redeploy was at 23:49, prompt version 2
got the label `candidate` at 23:50, and `make lab-7-solution` ran at 00:06. The prompt comparison rows (version 1,
version 2, the **Metrics** tab and the second status bot row) come from a second run on 2026-12-10, the one in
Lecture 7.6: version 2 got the label `candidate` at 04:47, and the window is 04:47–05:07. **Your numbers will differ**:
they depend on your CPU and on chance (each question picks a prompt version at random).

PromQL: Prometheus **Query** page. Langfuse: the UI, or the Langfuse metrics API (see the notes below the table).

| Value | Result | Query or place | Window |
|---|---|---|---|
| Langfuse pods | 6, all `Running` (`langfuse-web` restarted 2 times at start) | `kubectl -n langfuse get pods` | after `make lab-7` |
| Questions per minute | 2.9 | `sum(rate(askdocs_requests_total[10m]))*60` (PromQL) | 00:07–00:17 |
| Spans received by the Collector per minute | 28.2 | `sum(rate(otelcol_receiver_accepted_spans[10m])) * 60` (PromQL) | 00:07–00:17 |
| Spans sent per minute, per exporter | `otlp_grpc/tempo` 28.2, `debug` 28.2, `otlp_http/langfuse` 19.6 (69%: the HTTP spans are dropped) | `sum by (exporter) (rate(otelcol_exporter_sent_spans[10m])) * 60` (PromQL) | 00:07–00:17 |
| Failed span exports | none (no series) | `sum(otelcol_exporter_send_failed_spans)` (PromQL) | since start |
| One question in Langfuse (user `asha`, `Which regions do you support?`) | 8.19 s, 567 tokens, 2 model calls: 271 in + 13 out = $0.000336, then 212 in + 71 out = $0.000567; total $0.000903 | Part 3, trace view | one trace, 23:19 |
| Observations per question in Langfuse | 7: `invoke_agent AskDocs`, 2 × `step model`, 2 × `chat small`, `step tools`, `search_docs` | Part 3, trace view | one trace |
| Version 1: questions, `cites_doc`, cost per question | 15, 0.00, $0.000879 | Langfuse metrics API, queries A and B below | 04:47–05:07 (10 Dec) |
| Version 2: questions, `cites_doc`, cost per question | 30, 0.57, $0.000959 (+9%) | Langfuse metrics API, queries A and B below | 04:47–05:07 (10 Dec) |
| **Metrics** tab, version 1 | median latency 4.203 s, median input tokens 273, median output tokens 16, median cost $0.000359, 30 generations, `cites_doc` 0.00 | **Prompts** > `askdocs-system` > **Metrics** | 04:47–05:07 (10 Dec) |
| **Metrics** tab, version 2 | median latency 6.658 s, median input tokens 292, median output tokens 32, median cost $0.000421, 60 generations, `cites_doc` 0.57 | **Prompts** > `askdocs-system` > **Metrics** | 04:47–05:07 (10 Dec) |
| Status bot (built-in prompt, model `premium`): share of all model cost | 72% ($0.0735 of $0.1025, 19 of 81 model calls; up to 4,149 input tokens per question) | Langfuse metrics API, query B; `kubectl -n askdocs logs deploy/loadgen` | 23:51–00:06 |
| Status bot, second run: share of all model cost | 62% ($0.0677 of $0.1097; 16 questions, 32 of 122 model calls) | Langfuse metrics API, queries A and B | 04:47–05:07 (10 Dec) |
| p95 answer time | 27.9 s | `histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[10m])))` (PromQL) | 00:07–00:17 |

Notes:
- Langfuse metrics API (a read-only API for counts and sums). Run it next to the port-forward from the Start step:

  ```bash
  PK=$(kubectl -n langfuse get secret langfuse-init -o jsonpath='{.data.public-key}' | base64 -d)
  SK=$(kubectl -n langfuse get secret langfuse-init -o jsonpath='{.data.secret-key}' | base64 -d)
  lfm() { curl -s -u "$PK:$SK" "http://localhost:3001/api/public/v2/metrics?query=$(python3 -c 'import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1]))' "$1")"; echo; }
  ```

  Query A, the score and the number of questions per prompt version (by trace tag):

  ```bash
  lfm '{"view":"scores-numeric","fromTimestamp":"2026-12-09T23:17:00Z","toTimestamp":"2026-12-09T23:37:00Z","dimensions":[{"field":"name"},{"field":"tags"}],"metrics":[{"measure":"value","aggregation":"avg"},{"measure":"count","aggregation":"count"}],"filters":[]}'
  ```

  Query B, the cost and tokens of the model calls per prompt version and model. Cost per question = cost ÷ questions from query A.

  ```bash
  lfm '{"view":"observations","fromTimestamp":"2026-12-09T23:17:00Z","toTimestamp":"2026-12-09T23:37:00Z","dimensions":[{"field":"promptVersion"},{"field":"providedModelName"}],"metrics":[{"measure":"totalCost","aggregation":"sum"},{"measure":"inputTokens","aggregation":"sum"},{"measure":"outputTokens","aggregation":"sum"},{"measure":"count","aggregation":"count"}],"filters":[{"column":"type","operator":"=","value":"GENERATION","type":"string"}]}'
  ```

  Times in the API are UTC: 23:17 UTC on 9 Dec is 04:47 IST on 10 Dec. Change them to your own window.
- The Langfuse v4 trace list APIs (`/api/public/traces`, `/api/public/v2/scores`) are not available in this
  mode. Use the metrics API, `/api/public/v2/observations`, or the UI.
- The p95 answer time is higher than in Lab 6 (18.9 s). In our first run the model server (`ollama`) restarted
  3 times: it reached its old memory limit of 4 GiB and was stopped (`OOMKilled`). Its prompt cache is now capped
  at 1 GiB and its limit is 5 GiB (`k8s/base/10-ollama.yaml`). In a second run on 2026-12-10 (23 minutes under
  load) it did not restart, its memory peaked at 3.66 GiB, and the p95 was 25.2 s. Check the restarts with
  `kubectl -n askdocs get pod -l app=ollama` (RESTARTS).
- Memory: the kind node used 7.7 GiB at the end of Lab 6, with Loki and Alloy on. With Langfuse on and Loki and
  Alloy off, it used 9.2–10.2 GiB under load (`docker stats --no-stream aiobs-control-plane`, sampled for
  30 minutes). In the second run (2026-12-10, `make lab-7` twice, then 23 minutes under load with Tasks 1 and 2)
  it stayed at 9.1–9.3 GiB, with a peak of 10.2 GiB while `make lab-7` ran. The `langfuse` namespace used 1.70 GB: `langfuse-web` 810 MB, `langfuse-worker` 409 MB,
  `clickhouse-0` 214 MB, `seaweedfs-0` 182 MB, `langfuse-postgresql-0` 75 MB, Valkey 7 MB.
  PromQL: `sum by (pod) (container_memory_working_set_bytes{namespace="langfuse",container!=""})`.
