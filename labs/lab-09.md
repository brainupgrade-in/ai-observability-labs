# Lab 9: TokenOps: measure, cap, cut

**Goal:** see where the tokens go, give every user, team, app and agent its own gateway key, cap the noisiest
agent with a model allow-list and a daily budget, then fix it and show the change in numbers.
**Time:** about 60 minutes, plus 10 minutes of load before you start.

## What you will build

```
load generator: 5 users and the status bot, each with its own gateway key
   |  POST /ask   header "Authorization: Bearer <its key>"
   v
AskDocs: passes the caller's key on to the gateway (no key sent: it uses its own key, "app-askdocs")
   |
   v
LiteLLM gateway: is this key allowed this model? is its budget used up?
   |-- no  -> refuses the call (HTTP 403 or 422), AskDocs answers "refused by the gateway"
   |-- yes -> calls the model, adds the cost to the key's spend
   |
   +-- keys, teams, budgets, spend  ->  litellm-db (Postgres)
   +-- /metrics with api_key_alias and team_alias  ->  Prometheus  ->  Grafana
```

- A **virtual key** (here: gateway key) is an API key that the gateway makes. Each key has its own name (alias),
  team, spend, budget and list of allowed models. The real model behind it needs no key of its own.
- A **team** groups keys. The gateway adds up the spend of all keys in a team.
- A **budget** is the most a key may spend in a period, for example $2 per day. Then the gateway refuses its calls.
- A **model allow-list** is the list of models a key may use. Other models are refused.

New in this lab:

| Part | What it is | File |
|---|---|---|
| Gateway database | Pod `litellm-db-...`, image `postgres:18.3`, 1 GiB disk. Keys and spend live here. | `k8s/tokenops/postgres.yaml` |
| Keys and teams | 7 keys in 2 teams, made by the gateway at install time, kept in the Secret `gateway-keys` | `scripts/tokenops.sh` |
| Key forwarding | The load generator sends each user's key; AskDocs passes it on | `apps/loadgen/loadgen.py`, `apps/askdocs/app/main.py`, `agent.py` |
| Refusals | AskDocs counts a refused call as `askdocs_requests_total{status="refused"}`, not as an error | `apps/askdocs/app/main.py` |
| Dashboard row | **Gateway keys (Lab 9)** on the token economics dashboard: spend, prompt size and refusals per key | `labs/solutions/lab-04/askdocs-tokens.json` |

The keys:

| Key alias | Team | Used by |
|---|---|---|
| `user-asha`, `user-ben`, `user-chen`, `user-dina`, `user-eli` | `support` | the 5 simulated users, one key each |
| `agent-status-bot` | `agents` | the status bot |
| `app-askdocs` | (none) | AskDocs itself, when a caller sends no key (for example `make ask`) |

**Memory:** the gateway database uses about 80 MB. LiteLLM uses about 30 MB more with a database (about 1.1 GB in
total). Langfuse stays off, Loki, Alloy, Tempo and Alertmanager stay on. The kind node used about 8.9 GiB in our run.

## Start

```bash
make lab-9
```

This brings the cluster to the end of Lab 8, with load on and the cost spike off. Then it installs the gateway
database, connects LiteLLM to it, makes the teams and keys, and restarts AskDocs and the load generator.
It takes 5–10 minutes.

Open 3 more terminals and keep them running:

```bash
# Terminal 2: the gateway API on http://localhost:4400
kubectl -n askdocs port-forward svc/litellm 4400:4000
```

```bash
# Terminal 3: Prometheus on http://localhost:9090
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```

```bash
# Terminal 4: every answer and every refusal of the simulated users
kubectl -n askdocs logs deploy/loadgen -f
```

In your first terminal, make 2 short names for the gateway calls. `MK` holds the lab-only master key, which may
change every key:

```bash
GW=http://localhost:4400
MK="Authorization: Bearer sk-lab-master-key"
```

**Wait 10 minutes** so there is data.

## Part 1: Where the tokens go

Every model call sends the **whole prompt** again: the system prompt, the tool list, the chat history and the
question. The model reads all of it every time. The answer is short.

1. In Prometheus (http://localhost:9090), run:

   ```
   sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_total_tokens_metric_total[10m]))
   ```

   This is the share of input tokens in all tokens. Ours: `0.91` (91%).

2. The same, per gateway key:

   ```
   sum by (api_key_alias) (rate(litellm_input_tokens_metric_total[10m]))
   /
   sum by (api_key_alias) (rate(litellm_total_tokens_metric_total[10m]))
   ```

   You should see 6 lines. `agent-status-bot` is the highest. Ours: `0.976`. The humans: `0.87`–`0.89`.

3. Look at the status bot in Terminal 4. `in=` is the input tokens of one run (one question, 2 model calls):

   ```bash
   kubectl -n askdocs logs deploy/loadgen | grep status-bot | head -12
   ```

   You should see `in=` grow by about 150 with every run, for example `in=499`, `in=649`, `in=799` ... It stops
   growing at about 1,550–1,650. The bot asks every check in the **same chat session**, so AskDocs sends all
   earlier checks again with each new one. AskDocs keeps only the last 30 messages, so the growth stops there.
   The question and the answer (`out=`) stay the same size. (The first 1 or 2 runs may show `in=281` and
   `tools=[]`: the model answered "OK" without searching the docs.)

Remember the 2 reasons: input tokens are read again on **every** call, and an agent loop makes **several** calls
per question.

## Part 2: Measure: one gateway key per user, team, app and agent

1. List the keys:

   ```bash
   make keys
   ```

   You should see 7 keys, like this (ours, 10 minutes after `make lab-9`):

   ```
   KEY ALIAS          TEAM          SPEND   BUDGET RESETS  MODELS
   agent-status-bot   agents       0.0242        - -       all
   app-askdocs        -            0.0009        - -       all
   user-asha          support      0.0296        - -       all
   user-ben           support      0.0269        - -       all
   user-chen          support      0.0273        - -       all
   user-dina          support      0.0263        - -       all
   user-eli           support      0.0263        - -       all
   ```

   `SPEND` is in US dollars, since the key was made (`make lab-9` sets the status bot's spend to 0). The gateway
   writes spend to its database in batches, so `SPEND` can be up to 1 minute behind Prometheus.
   `BUDGET` and `RESETS` are empty: no key has a budget yet. `MODELS all`: every key may use every model.

2. See which keys the load generator has. The keys are in the Secret `gateway-keys`, one entry per name:

   ```bash
   kubectl -n askdocs describe secret gateway-keys
   ```

   You see 7 names (`asha` ... `status-bot`, `askdocs`) and their sizes, not the keys. Kubernetes puts each entry
   as a file in `/etc/gateway-keys/` in the load generator and in AskDocs. For each question, the load generator
   reads the file of that user and sends the key in the `Authorization` header.

**Task 1: spend per hour, by key.** In Prometheus, write a query for the spend per hour of each gateway key, at
the pace of the last 10 minutes. Start from the Lab 3 query `sum(rate(litellm_spend_metric_total[10m])) * 3600`,
and group by the label `api_key_alias`.

<details><summary>Answer</summary>

```
sum by (api_key_alias) (rate(litellm_spend_metric_total[10m])) * 3600
```

</details>

3. Which key spends the most? Ours: `agent-status-bot` $0.139 per hour, each human $0.017–0.029 per hour.
   One agent spends more than all 5 people together.

4. Now group by team: change `api_key_alias` to `team_alias`. Ours: `agents` $0.139, `support` $0.121.
   A team is how you show a cost to the group that owns it.

5. Open http://localhost:3000/d/askdocs-tokens (admin / lab-admin). At the bottom, click the row
   **Gateway keys (Lab 9)** to open it. It has 5 panels:

   | Panel | What it shows |
   |---|---|
   | Spend per hour, by gateway key | Task 1 as a graph. `None` is the master key: calls from before Lab 9. |
   | Mean prompt size, by gateway key | Input tokens per model call, per key |
   | Calls refused by the gateway, by key and reason | Empty for now. Part 3 fills it. |
   | Spend per hour, by team | Step 4 as a graph |
   | Budget left, keys with a budget | Empty for now: no key has a budget |

6. **Find the noisy agent.** Run the prompt size per key in Prometheus:

   ```
   sum by (api_key_alias) (increase(litellm_input_tokens_metric_total[10m]))
   /
   sum by (api_key_alias) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m]))
   ```

   Ours: `agent-status-bot` 491 tokens per model call, the humans 262–420. On the dashboard, the status bot's
   line goes up; the humans' lines stay flat.

7. Write down the **before** values. You compare them with the fix in Part 4.

   | Value | How | Before (ours) |
   |---|---|---|
   | Status bot: spend per hour | Task 1 query, `agent-status-bot` | $0.139 |
   | Status bot: input tokens per run | Terminal 4, `in=` of the last status-bot line | 1,399 |
   | Status bot: input tokens per model call | step 6 query | 491 |

## Part 3: Cap: a model allow-list and a daily budget

Caps work at the gateway. The agent does not need to change, and it cannot get around them.

**Task 2: a model allow-list.** The status bot asks "has anything changed?". It does not need the expensive model
`premium` ($3 per 1M input tokens). Allow its key only `small` ($1 per 1M input tokens).

1. Change the key. `/key/update` changes only the fields you send. `-w` prints the HTTP status:

   ```bash
   curl -s $GW/key/update -H "$MK" -H 'content-type: application/json' \
     -d '{"key_alias": "agent-status-bot", "models": ["small"]}' -o /dev/null -w '%{http_code}\n'
   ```

   You should see `200`. `make keys` now shows `small` in **MODELS** for `agent-status-bot`.

2. Watch Terminal 4. Within 1 minute the status bot is refused:

   ```
   status-bot  REFUSED 403 The requested model 'premium' is not available for this API key, or the model name is invalid. Check the models available to you and try again.
   ```

   The bot still asks for `premium` (the setting `STATUS_BOT_MODEL` in `k8s/base/40-loadgen.yaml`).

3. See the refusals in Prometheus:

   ```
   sum by (api_key_alias, exception_class) (increase(litellm_proxy_failed_requests_metric_total[5m]))
   ```

   You should see `agent-status-bot`, `ModelAccessDeniedProxyException`, about 1 per minute (ours: 3.1 in
   5 minutes). Ignore lines with the value 0. AskDocs counts them too, with the status `refused`:

   ```
   sum by (status) (increase(askdocs_requests_total[5m]))
   ```

   Ours: `ok` 12.6, `refused` 3.1. A refusal is a decision of the gateway, not a fault in AskDocs. So it is `refused`, not `error`, and the
   error SLO from Lab 8 does not count it.

4. Fix the caller: tell the bot to use `small`.

   ```bash
   kubectl -n askdocs set env deploy/loadgen STATUS_BOT_MODEL=small
   ```

   The load generator restarts, so Terminal 4 stops. Run its command again
   (`kubectl -n askdocs logs deploy/loadgen -f`). Within 1 minute you see a normal `status-bot ... in=` line.
   AskDocs did not restart, so the bot's chat history is still there and `in=` is still large.

**Task 3: a daily budget.** A real daily budget for this bot would be a few dollars. To see the effect in minutes,
give it a tiny one: half a cent ($0.005) per day.

5. Change the key. `"spend": 0` starts the count from now:

   ```bash
   curl -s $GW/key/update -H "$MK" -H 'content-type: application/json' \
     -d '{"key_alias": "agent-status-bot", "max_budget": 0.005, "budget_duration": "1d", "spend": 0}' -o /dev/null -w '%{http_code}\n'
   ```

   `make keys` shows `BUDGET 0.005`, `RESETS 1d`, `SPEND 0.0000`.
   `budget_duration: 1d` sets the spend back to 0 once a day, at midnight UTC.

6. Watch Terminal 4. After about 3 runs (about 4 minutes), the bot is refused:

   ```
   status-bot  REFUSED 422 Budget has been exceeded! Key=agent-status-bot (sk-...xTJA) Current cost: 0.005058, Max budget: 0.005
   ```

   Wait for a second `REFUSED 422` line (1 minute later), so Prometheus has a refusal to count.

   Before each call, the gateway checks the key's spend. When it is over the budget, the call is refused with
   HTTP 422. The spend can go a little over the budget (here $0.005058): the call that crossed the line was
   already allowed. The other keys go on as before.

   Why does AskDocs set `max_tokens=512` on each model call (`apps/askdocs/app/agent.py`)? Before a call, the
   gateway also sets aside the most the call could cost. Without a cap it assumes 16,384 output tokens, which is
   $0.08 on `small`. Then a budget this small refuses every call at once.

7. See it in 3 places:
   - `make keys`: `SPEND` of `agent-status-bot` is at or above its budget.
   - Prometheus: `litellm_remaining_api_key_budget_metric{api_key_alias="agent-status-bot"}` is below 0. Ours: `-0.000058`.
   - The dashboard row **Gateway keys (Lab 9)**: **Calls refused** shows `BudgetExceededError`, and
     **Budget left** drops below 0.

A budget is a safety net: it stops runaway spend, but the bot now does no work at all. The real fix is to
make the bot cheaper. That is Part 4.

## Part 4: Cut: fix the status bot and show the change

**Ways to cut tokens**:

| Way | When it fits | In this lab |
|---|---|---|
| Remove wasted calls | A call whose answer you do not use, or a check that runs when nothing changed | **Stretch task 1**: call the model only when the docs change |
| Shrink the context | The prompt carries history or documents the call does not need | **Task 4**: a new session for each check |
| Pick the right model | A simple task runs on an expensive model | Task 2: `premium` to `small` |
| Cache | The same question is asked again and again | not used here |

1. Give the bot its real daily budget, $2, and start the day again:

   ```bash
   curl -s $GW/key/update -H "$MK" -H 'content-type: application/json' \
     -d '{"key_alias": "agent-status-bot", "max_budget": 2, "budget_duration": "1d", "spend": 0}' -o /dev/null -w '%{http_code}\n'
   ```

   `make keys` shows `BUDGET 2.000` and `SPEND 0.0000`. Within about 1 minute Terminal 4 shows normal status-bot
   lines again.

**Task 4: stop the prompt from growing.** Each check is new. It needs no history of earlier checks.

2. Open `apps/loadgen/loadgen.py` and find the comment `Lab 9, task 4`. Below it, the bot sends the same
   `session_id` every time: `"session_id": "status-bot"`. Give each check a new session instead. One way:

   ```python
           payload = {"user": "status-bot", "session_id": f"status-bot-{time.time_ns()}",
   ```

3. Build and restart the load generator:

   ```bash
   make loadgen-redeploy
   ```

   Run the Terminal 4 command again. You should see the status bot at `in=281 out=2 tools=[]` every run, and it
   does not grow. With no history, the model just answers "OK": 1 model call per run instead of 2.

Stuck? Run `make lab-9-solution`. It copies `labs/solutions/lab-09/loadgen.py` into `apps/loadgen/`, sets
`STATUS_BOT_MODEL=small`, redeploys the load generator, and gives the status-bot key the allow-list `small`
and the budget $2 per day.

4. **Wait 10 minutes.** Then measure the **after** values with the same queries as in Part 2, step 7:

   | Value | Before (ours) | After (ours) | Change |
   |---|---|---|---|
   | Status bot: spend per hour | $0.139 | $0.016 | −88% |
   | Status bot: input tokens per run | 1,399 | 281 | −80% |
   | Status bot: input tokens per model call | 491 | 281 | −43% |
   | Status bot: spend per day, at this pace (× 24) | $3.34 | $0.39 | now fits in the $2 budget |

   The bot now spends less than any one person (they spend $0.020–0.029 per hour).

5. Open the dashboard with the time range **Last 1 hour** and the row **Gateway keys (Lab 9)**. Find the whole
   story on the `agent-status-bot` lines: spend drops when it moves to `small`, refusals follow, and then the
   prompt size falls to the humans' level after the fix.

## Stretch task 1: remove the call

After Task 4 the bot is cheap, but its call still checks nothing: every run reads 281 tokens and writes "OK".
The best cut is to not make the call. Check a cheap signal first, and call `/ask` only when it changes.

Here the signal is a docs version in an environment variable, `DOCS_VERSION`. In a real system it could be the
`resourceVersion` of the docs ConfigMap, or the time the docs were last published.

1. In `status_bot()` in `apps/loadgen/loadgen.py`, remember the version the bot checked last, and skip the call
   when it is the same. One way:

   ```python
   def status_bot() -> None:
       last_version = None
       while True:
           version = os.environ.get("DOCS_VERSION", "1")
           if version == last_version:  # nothing changed: no model call
               time.sleep(BOT_INTERVAL)
               continue
           last_version = version
           payload = ...  # the rest of the loop as before
   ```

2. Run `make loadgen-redeploy`, then the Terminal 4 command again. You see **one** status-bot line, then none.
3. "Publish" new docs: `kubectl -n askdocs set env deploy/loadgen DOCS_VERSION=2`. Its pod restarts
   (run the Terminal 4 command again) and the bot checks once more, then stays quiet.
4. After 10 minutes, the Task 1 query shows `agent-status-bot` at about $0 per hour. A cap or a smaller prompt makes
   a useless call cheaper. Removing it makes it free.

To undo it: `kubectl -n askdocs set env deploy/loadgen DOCS_VERSION-`, then `make lab-9-solution`. It puts back the
Task 4 version of `loadgen.py` and redeploys it. (`git checkout apps/loadgen/loadgen.py` would also undo your Task 4 fix.)

## Stretch task 2: cap a new agent before it runs

Cap an agent **before** it runs. In Lab 8, `make spike-on` started 2 "batch-job" agents on the expensive model
`large`. Give `batch-job` its own key that may use only `small`, with $0.50 per day:

```bash
KEY=$(curl -s $GW/key/generate -H "$MK" -H 'content-type: application/json' \
  -d '{"key_alias": "agent-batch-job", "team_id": "agents", "models": ["small"], "max_budget": 0.5, "budget_duration": "1d"}' \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
kubectl -n askdocs patch secret gateway-keys -p "{\"stringData\": {\"batch-job\": \"$KEY\"}}"
```

Then run `make spike-on`. What does Terminal 4 show for `batch-job`? What does the **Calls refused** panel show?
The batch jobs have no pause, so the refusals come very fast (ours: about 1,200 in 1 minute). Run `make spike-off`
soon. Then delete the key and its Secret entry:

```bash
curl -s $GW/key/delete -H "$MK" -H 'content-type: application/json' -d '{"key_aliases": ["agent-batch-job"]}'
kubectl -n askdocs patch secret gateway-keys --type=json -p '[{"op": "remove", "path": "/data/batch-job"}]'
```

## Check your understanding

- An agent's answers are short, but its bill is large. Name 2 reasons why input tokens are most of the bill.
- Why give each agent its own key, when the `end_user` label already tells you who asked?
- What is the difference between a model allow-list and a budget? Which one stopped the status bot first, and why?
- The budget refused the bot. Why is that not the real fix?
- The fix cut the bot's input tokens per run by about 80%. Its spend per hour fell by about 88%. Why is the
  second number bigger?
- AskDocs counts refused calls as `refused`, not `error`. When could that hide a real problem?

## If something goes wrong

| Problem | Fix |
|---|---|
| `make lab-9` stops at `Waiting for deployment "litellm" rollout to finish` | LiteLLM creates its tables on the first start (1–3 minutes). Check `kubectl -n askdocs logs deploy/litellm --tail=20`. If the pod shows `OOMKilled` (`kubectl -n askdocs get pods`), Docker needs more memory. |
| `make keys` or `curl` says `Connection refused` | Start the Terminal 2 port-forward again. It stops when LiteLLM restarts. |
| `curl ... /key/update` prints `401` | `MK` is not set in this terminal. Run the 2 lines from the Start step again. |
| `curl ... /key/update` prints `400` or `404` | Check the key alias: `agent-status-bot`. `make keys` lists the aliases. |
| No `REFUSED 403` after Task 2 | Is `STATUS_BOT_MODEL` still `premium`? `kubectl -n askdocs get deploy loadgen -o yaml \| grep -A1 STATUS_BOT_MODEL`. |
| No `REFUSED 422` after 10 minutes | Check `make keys`: the budget must be `0.005` and `RESETS 1d`. Is the bot running at all (Terminal 4)? A slower laptop spends more slowly: wait longer. |
| The status bot is still refused after Part 4, step 1 | The gateway reads the key again within about 1 minute. Check `make keys`: `BUDGET 2.000`, `SPEND` near 0. |
| Every call of a key is refused at once, even with spend 0 | The budget is smaller than the most one call can cost (input + `max_tokens` output). Use a bigger budget. |
| The Prometheus queries show `None` as a key | That is the master key: calls made before `make lab-9`, or by a pod that started before the Secret existed. It goes away after 10 minutes. |
| `in=` still grows after `make loadgen-redeploy` | Check your change: `grep -n session_id apps/loadgen/loadgen.py`. The status bot line must use `time.time_ns()`. |

## Clean up / reset

- To go back to the start of this lab, put the starter code back:

  ```bash
  git checkout apps/loadgen/loadgen.py
  make lab-9
  ```

  `make lab-9` takes the budget and the allow-list off the status-bot key, sets its spend to 0, sets
  `STATUS_BOT_MODEL` back to `premium` and restarts AskDocs (which clears the chat history).
- The gateway database stays on in later labs. Without it, LiteLLM would lose the keys. It uses about 80 MB.
- To remove the keys and the database, run `kubectl -n askdocs set env deploy/litellm DATABASE_URL-`, then
  `kubectl delete -f k8s/tokenops/` and `kubectl -n askdocs delete secret gateway-keys litellm-db`.
  Then run `make lab-1`: the load generator and AskDocs go back to the master key.

## Reference values

Measured on 2026-12-09 (local time, IST = UTC + 5:30), with the standard load (`make load-on`: 5 users and the
status bot) running the whole time, Langfuse off, Loki, Alloy, Tempo and Alertmanager on. `make lab-9` finished at
06:50. Task 2 ran at 07:00:20, `STATUS_BOT_MODEL=small` at 07:03:34, Task 3 at 07:04:17, the $2 budget at 07:08:31
and Task 4 (`make loadgen-redeploy`) at 07:08:38. **Your numbers will differ**: they depend on your CPU.

PromQL: Prometheus **Query** page.

| Value | Result | Query or command | Window or time |
|---|---|---|---|
| Input share of all tokens | 0.91 | `sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_total_tokens_metric_total[10m]))` | 06:50–07:00 |
| Input share, per key | `agent-status-bot` 0.976; humans 0.87–0.89; after the fix the bot is at 0.993 | `sum by (api_key_alias) (rate(litellm_input_tokens_metric_total[10m])) / sum by (api_key_alias) (rate(litellm_total_tokens_metric_total[10m]))` | 06:50–07:00; 07:10–07:20 |
| Status bot input tokens per run (2 model calls), growing | 281, 281, 499, 649, 799, 949, 1,099, 1,249, 1,399, then 1,549 and 1,561 (flat) | `kubectl -n askdocs logs deploy/loadgen \| grep status-bot` | 06:50–07:08 |
| Spend per hour, per key | `agent-status-bot` $0.139; humans $0.017–0.029 | `sum by (api_key_alias) (rate(litellm_spend_metric_total[10m])) * 3600` | 06:50–07:00 |
| Spend per hour, per team | `agents` $0.139; `support` $0.121 | `sum by (team_alias) (rate(litellm_spend_metric_total[10m])) * 3600` | 06:50–07:00 |
| Input tokens per model call, per key | `agent-status-bot` 491; humans 262–420 | `sum by (api_key_alias) (increase(litellm_input_tokens_metric_total[10m])) / sum by (api_key_alias) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m]))` | 06:50–07:00 |
| First refusal by the allow-list | 7 s after Task 2: `REFUSED 403 The requested model 'premium' is not available for this API key ...` | Terminal 4 | 07:00:27 |
| Refused calls, allow-list | 3.1 (`ModelAccessDeniedProxyException`) | `sum by (api_key_alias, exception_class) (increase(litellm_proxy_failed_requests_metric_total[5m]))` | 06:58:30–07:03:30 |
| AskDocs questions by status | `ok` 12.6, `refused` 3.1 | `sum by (status) (increase(askdocs_requests_total[5m]))` | 06:58:30–07:03:30 |
| First refusal by the budget ($0.005 per day) | after 3 runs, 4 min 7 s: `Current cost: 0.005058, Max budget: 0.005` | Terminal 4 | 07:08:24 |
| Budget left after the refusal | -0.000058 | `litellm_remaining_api_key_budget_metric{api_key_alias="agent-status-bot"}` | 07:08:30 |
| Status bot after the fix | `in=281 out=2 tools=[]` on all 11 runs (1 model call per run) | `kubectl -n askdocs logs deploy/loadgen \| grep status-bot` | 07:09–07:20 |
| Status bot spend per hour, after | $0.016 (−88%); humans $0.020–0.029 | Task 1 query | 07:10–07:20 |
| Status bot input tokens per model call, after | 281 (−43%) | Part 2, step 6 query | 07:10–07:20 |
| Spend per hour, per team, after | `agents` $0.016; `support` $0.123 | `sum by (team_alias) (rate(litellm_spend_metric_total[10m])) * 3600` | 07:10–07:20 |
| Stretch: `batch-job` with the allow-list `small` | about 1,200 `REFUSED 403` for `large` in 1 minute | Calls refused query | 07:22 |

Notes:
- Memory (`docker stats --no-stream aiobs-control-plane`): the kind node used 8.79 GiB at the end of Lab 8 and
  8.86–8.93 GiB in Lab 9 under load. By namespace (PromQL `sum by (namespace) (container_memory_working_set_bytes{container!=""})`):
  `askdocs` 5.1 GB (`ollama` 3.8 GB, `litellm` 1.08 GB, `litellm-db` 74–81 MB, `askdocs` 109 MB, `loadgen` 18 MB),
  `kube-system` 1.2 GB, `monitoring` 1.1 GB, `tracing` 0.24 GB, `logging` 0.17 GB.
- LiteLLM used 1.05 GB before Lab 9 and 1.08 GB with the database, with a peak of 1.13 GB while it created its
  tables on the first start. Its memory limit is 1.5 GiB (`k8s/base/20-litellm.yaml`).
- `make lab-9` takes about 6 minutes when run again (06:44–06:50). During it, Langfuse starts for a few minutes
  (the Lab 7 steps) and then stops.
- The status bot's growth per run (+150 tokens) and where it stops (1,561 here, 1,653 in an earlier run) depend
  on the length of the model's answers.
