# Lab 8: Alerts and SLOs

**Goal:** turn metrics into alerts. Route and group them in Alertmanager, write SLO alerts for latency, errors
and answer quality, alert on token burn rate and on a budget forecast, then create a cost-spike alert and see it fire.
**Time:** about 2 hours of wall time: 1 hour of load before Part 4 (you work on Parts 1 to 3 during it), 25 minutes
of spike, then up to 1 hour for the budget alert to resolve.

## What you will build

```
Prometheus: every 30 s it runs the rules in k8s/alerting/
   |  an alert is "pending" while its condition is true, and "firing" once it stayed true for the "for:" time
   v
Alertmanager: route (who gets it?) -> group (one message per alert name) -> silence / inhibit (mute it?)
   |  webhook (an HTTP POST)
   v
alert-receiver: prints one line per alert  ->  kubectl -n monitoring logs deploy/alert-receiver -f
```

- **Alertmanager** gets alerts from Prometheus. It decides who gets each alert, puts related alerts in one
  message, and can mute them. It is part of kube-prometheus-stack, like Prometheus.
- A **webhook** is an HTTP POST to a URL. Real teams send alerts to Slack, email or a pager. Here a small pod,
  the **alert receiver**, prints them, so you need no account.
- An **SLO** (service level objective) is a target for the share of good events, for example "99% of questions
  get an answer".

New in this lab:

| Part | What it is | File |
|---|---|---|
| Alertmanager config (routes, receiver, inhibit rule) | Installed since Lab 2, used from this lab on. Pod `alertmanager-monitoring-kube-prometheus-alertmanager-0`, image `quay.io/prometheus/alertmanager:v0.35.1` (from the chart) | `k8s/monitoring/values.yaml`, section `alertmanager` |
| Alert receiver | Pod `alert-receiver-...`, image `python:3.12.16-slim`, a 30-line Python web server | `k8s/alerting/alert-receiver.yaml` |
| SLO rules | Recording rules for the bad share of questions, and 3 burn-rate alerts | `k8s/alerting/slo-rules.yaml` |
| Cost rules | Spend per hour, token burn rate, budget forecast, and 2 alerts. You add a third. | `k8s/alerting/cost-rules.yaml` |
| Answer quality counter | `askdocs_answers_total{quality="answered"\|"no_answer"}` in AskDocs | `apps/askdocs/app/metrics.py`, `evals.py`, `main.py` |
| Cost spike | 2 "batch-job" agents in the load generator, off until you run `make spike-on` | `apps/loadgen/loadgen.py` |

**Memory:** Lab 8 does not use Langfuse, so `make lab-8` stops it (it frees about 1.7 GB). It starts Loki and
Alloy again (Lab 5). Alertmanager and the alert receiver use about 65 MB together.

## Start

```bash
make lab-8
```

This brings the cluster to the end of Lab 7, with load on. Then it stops Langfuse, starts Loki and Alloy, and
deploys the alert receiver and the rules. It takes 5–10 minutes.

Open 3 more terminals and keep them running:

```bash
# Terminal 2: Prometheus on http://localhost:9090
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```

```bash
# Terminal 3: Alertmanager on http://localhost:9093
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-alertmanager 9093
```

```bash
# Terminal 4: the alerts that reach the receiver
kubectl -n monitoring logs deploy/alert-receiver -f
```

Terminal 4 shows `alert-receiver: waiting for Alertmanager on port 8080`. It stays quiet until an alert of
ours fires.

**Wait 10 minutes** so the new rules have data. Then work on Parts 1 to 3 while the load runs. Start Part 4
only after about 1 hour of load, once you have checked your budgets (end of Part 3).

In this lab you run `amtool`, the Alertmanager command line tool. It is inside the Alertmanager pod.
Make a short name for it in your first terminal, a shell function `am` (it works in bash and in zsh):

```bash
am() { kubectl -n monitoring exec alertmanager-monitoring-kube-prometheus-alertmanager-0 -c alertmanager -- amtool --alertmanager.url=http://localhost:9093 "$@"; }
```

A new terminal does not know `am`: run this line again there.

## Part 1: Alertmanager basics: route, group and silence

1. Open `k8s/monitoring/values.yaml` and find the section `alertmanager:` > `config:`.

   | Setting | Our value | What it does |
   |---|---|---|
   | `route.receiver` | `"null"` | The default receiver. `null` has no settings, so these alerts go nowhere. |
   | `route.group_by` | `[alertname]` | Alerts with the same name go in one message |
   | `group_wait` | `30s` | After the first alert of a new group, wait 30 s to collect more |
   | `group_interval` | `2m` | Send changes to a group (a new alert, a resolved alert) at most every 2 minutes |
   | `repeat_interval` | `1h` | Send the same firing alert again after 1 hour |
   | `routes[0].matchers` | `team="askdocs"` | Alerts with this label go to the receiver below |
   | `routes[0].receiver` | `askdocs-team` | A webhook to `http://alert-receiver.monitoring.svc:8080/`, with `send_resolved: true` |
   | `inhibit_rules` | critical hides warning | If an alert fires with `severity="critical"`, the `warning` alert of the same name is not sent |

2. Show the routing tree:

   ```bash
   am config routes show
   ```

   You should see:

   ```
   Routing tree:
   .
   └── default-route  receiver: null
       └── {team="askdocs"}  receiver: askdocs-team
   ```

3. Test where an alert would go, without sending one:

   ```bash
   am config routes test team=askdocs alertname=CostSpike
   am config routes test alertname=Watchdog
   ```

   You should see `askdocs-team`, then `null`.

4. Open http://localhost:9093. The **Alerts** page lists the active alerts, grouped by receiver. Now there is one
   group: `null` with `alertname="Watchdog"`. **Watchdog** is a test alert from kube-prometheus-stack. It always
   fires. If it ever stops, the path from Prometheus to Alertmanager is broken.

5. List the active alerts from the command line:

   ```bash
   am alert query
   ```

   You should see `Watchdog`, `active`.

## Part 2: SLOs for latency, errors and answer quality

Open `k8s/alerting/slo-rules.yaml`. It has 3 SLOs:

| SLO | Good event | Target | Error budget (bad share allowed) | Bad share, recorded as |
|---|---|---|---|---|
| Latency | the answer came within 45 s | 90% | 10% | `job:askdocs_slow_requests:ratio_rate5m` and `..._rate1h` |
| Errors | the question got an answer, not an error | 99% | 1% | `job:askdocs_failed_requests:ratio_rate5m` and `..._rate1h` |
| Answer quality | the answer does not say "the docs do not have it" | 90% | 10% | `job:askdocs_no_answer:ratio_rate5m` and `..._rate1h` |

Notes:
- Latency uses the histogram from Lab 2. The bucket `le="45.0"` counts the answers that took 45 s or less.
- Answer quality is new. Every question the simulated users ask **is** answered in the docs. So a reply such as
  "I couldn't find the answer in the docs" is a bad answer. `says_no_answer()` in `apps/askdocs/app/evals.py`
  checks for such phrases, and `main.py` counts the result in `askdocs_answers_total`. It is a simple phrase check,
  so it is sometimes wrong: "you don't have to pay" also counts as "no answer". The status bot is not
  counted: its question is a status check, and the docs do not answer it.
- A failed `search_docs` call (Lab 5, 1 in 10) often ends in a "no answer" reply. So tool errors show up here too.

1. In Prometheus (http://localhost:9090), run each of these 3 queries:

   ```
   job:askdocs_slow_requests:ratio_rate1h
   job:askdocs_failed_requests:ratio_rate1h
   job:askdocs_no_answer:ratio_rate1h
   ```

   You should see one number each, between 0 and 1. Ours: `0.018`, `0` and `0.072` (1.8%, 0% and 7.2%).

2. The **burn rate** says how fast you use the error budget: bad share ÷ error budget.

   | Burn rate | Meaning |
   |---|---|
   | 1 | You use the budget exactly as fast as allowed |
   | 2 | Twice too fast: a 30-day budget is gone in 15 days |
   | 6 | Six times too fast: a 30-day budget is gone in 5 days |

   Work out the latency burn rate in Prometheus:

   ```
   job:askdocs_slow_requests:ratio_rate1h / 0.10
   ```

3. Read the alerts at the bottom of the file. Each SLO has **2 alerts with the same name**:

   | Severity | Fires when | For |
   |---|---|---|
   | `warning` | burn rate above 2, over 1 hour **and** over 5 minutes | 2 minutes |
   | `critical` | burn rate above 6, over 1 hour **and** over 5 minutes | 2 minutes |

   Why 2 windows? The 1-hour window shows a real problem, not one slow answer. The 5-minute window shows that it
   is still going on. When the problem stops, the 5-minute window drops first and the alert ends quickly.

4. In Prometheus, open **Alerts** (top menu). Type `AskDocs` in **Filter by rule name or labels**. All 6 SLO
   alerts are green (`INACTIVE`).

## Part 3: Alert on cost: token burn rate and budget forecast

Open `k8s/alerting/cost-rules.yaml`. It records the budgets as metrics, so alerts and dashboards can use them.
They are made-up lab values:

| Budget | Metric | Value |
|---|---|---|
| Daily spend budget | `llm:daily_budget_usd` | $15 |
| Daily token budget | `llm:daily_token_budget` | 6,000,000 tokens |

1. Run these queries in Prometheus. They are recording rules from the same file:

   | Query | What it shows | Ours |
   |---|---|---|
   | `job:litellm_spend_usd_per_hour:rate5m` | Spend per hour, at the pace of the last 5 minutes | 0.34 |
   | `job:litellm_spend_usd_per_hour:rate1h` | Spend per hour, at the pace of the last hour | 0.42 |
   | `job:litellm_token_budget:burn_rate1h` | Token burn rate: tokens per day at this pace ÷ daily token budget | 0.70 |
   | `job:litellm_spend_usd:forecast24h` | **Budget forecast**: the cost of the next 24 hours, at the pace of the last hour | 10.1 |
   | `job:litellm_daily_budget:hours_it_lasts` | How many hours one daily budget lasts at this pace (under 24: it runs out before the day ends) | 36 |

2. The 2 cost alerts:

   | Alert | Fires when | For |
   |---|---|---|
   | `TokenBurnRateHigh` | token burn rate above 1, over 1 hour **and** over 5 minutes | 5 minutes |
   | `DailyBudgetForecast` | the 24-hour forecast is above the daily budget | 5 minutes |

**Your budgets must fit your laptop.** A faster CPU answers more questions, so it spends more. If your token burn
rate (`job:litellm_token_budget:burn_rate1h`) is above 0.9, or your forecast is above $13, raise that budget
in `k8s/alerting/cost-rules.yaml`, then run `kubectl apply -f k8s/alerting/cost-rules.yaml`.
A budget a little above normal use is the point: normal days stay quiet, a spike breaks it.

The status bot's prompt grows with its chat history (Lab 3), so normal spend rises for about an hour after
AskDocs restarts, until the history cap (30 messages) stops it. Section 9 fixes that. **Check your budgets after
that first hour, and before Part 4.**

**Expect to raise both budgets.** The "Ours" column above and the Reference values come from an earlier run, with
lower normal spend. In a fresh Lab 8 (2026-12-10), once the status bot's prompt hit its cap, normal load gave a
forecast of about $15.7 (above $15) and a token burn rate of about 1.0 against 6 million. So, with no spike at all,
`TokenBurnRateHigh` went `PENDING` and `DailyBudgetForecast` would have fired. We raised the budgets to **$20** and
**8,000,000** tokens: one daily budget then lasted about 30 hours, normal hours stayed quiet, and the spike in Part 4
still broke the budget. Lecture 8.3 shows this run.

## Part 4: Create a cost-spike alert and trigger it

The budget alerts above react slowly: they use a 1-hour pace. You also want a fast alert when spend suddenly jumps.

**Task 1: write the alert `CostSpike`.**

1. In `k8s/alerting/cost-rules.yaml`, find the comment `Lab 8, task 1`. Below it, add an alert that fires when
   the spend per hour at the pace of the last 5 minutes is more than 2 times the pace of the last hour, for
   2 minutes. Give it the labels `severity: warning` and `team: askdocs` (the label `team` routes it to the receiver).
   Use the 2 recording rules from Part 3. One way, with the same indent as the comment (8 spaces):

   ```yaml
           - alert: CostSpike
             expr: job:litellm_spend_usd_per_hour:rate5m > 2 * job:litellm_spend_usd_per_hour:rate1h
             for: 2m
             labels: {severity: warning, team: askdocs}
             annotations:
               summary: 'LLM spend jumped to {{ $value | printf "$%.2f" }} per hour, more than 2 times the last hour.'
   ```

   `$value` is the value of the left side of `>`: the spend per hour now.

2. Apply the file:

   ```bash
   kubectl apply -f k8s/alerting/cost-rules.yaml
   ```

3. In Prometheus > **Alerts**, type `CostSpike` in the filter. Within 1 minute you see `CostSpike`, green
   (`INACTIVE`).

Stuck? Run `make lab-8-solution`. It applies the solution from `labs/solutions/lab-08/cost-rules.yaml`. It also puts back
the file's budgets ($15 and 6 million), so raise them again as in Part 3, then apply the file.

**Task 2: trigger the spike and watch the alert fire.**

4. Start the spike:

   ```bash
   make spike-on
   ```

   The load generator restarts with 2 **batch-job** agents. Each asks question after question with no pause, on
   the gateway model `large`, in one long chat session. `large` is the same local model with a made-up price of
   $15 per 1M input tokens and $75 per 1M output tokens (`k8s/base/20-litellm.yaml`), like the biggest hosted
   models. This is a badly written agent: no pause, the most expensive model, and a history that grows with every call. Check it:

   ```bash
   kubectl -n askdocs logs deploy/loadgen | grep batch-job | head -3
   ```

   You should see `cost spike on, batch-job 1 of 2 started`, `... 2 of 2 started`, then lines such as
   `batch-job    32.2s in=572    out=94   tools=['search_docs']`. If you see nothing, wait 1 minute and run it
   again: the first answers take a while.

5. Watch the alert in Prometheus > **Alerts** (filter `CostSpike`). Reload the page every minute.
   - After about 2 minutes it turns **yellow**, `PENDING`: the condition is true, but not yet for 2 minutes.
   - 2 minutes later it turns **red**, `FIRING`. Prometheus sends it to Alertmanager.

6. Look at Terminal 4. About 30 s later (`group_wait`) the receiver prints:

   ```
   22:49:09 UTC notification to askdocs-team: group [alertname=CostSpike], 1 alert(s), status firing
   22:49:09 UTC   FIRING   CostSpike  severity=warning  LLM spend jumped to $2.28 per hour, more than 2 times the last hour.
   ```

   The times are in UTC.

7. In Alertmanager (http://localhost:9093) > **Alerts**, there is a new group: `askdocs-team` with
   `alertname="CostSpike"`. Click **+** next to it to see the alert and its labels.

**Wait 20 minutes** with the spike on. Look at Prometheus > **Alerts** and Terminal 4 from time to time.
The spike does more than cost money. What we saw:

| When (after `make spike-on`) | What happens | Why |
|---|---|---|
| 4 min | `CostSpike` fires | Spend per hour jumped from about $0.40 to $3–5 |
| 10 min | `DailyBudgetForecast` fires | The 1-hour pace (about $0.95 per hour by then) × 24 is above the $15 budget |
| 20 min | `AskDocsLatencySLOBurn` (warning) fires | The batch jobs keep the model busy. The users' questions wait in a queue: many take over 45 s. |
| 20 min | `CostSpike` **resolves**, while the spike still runs | The last hour now holds 20 minutes of spike. Its average rose to $1.34, so 2 × $1.34 = $2.67 was above the 5-minute pace of $2.63: "more than 2 times the last hour" is no longer true. |
| never (in our run) | `TokenBurnRateHigh` stays green | The spike lasted only 20 minutes. The 5-minute token burn rate went above 1, but the 1-hour burn rate stayed under 1, and the alert needs both. The cost rose mainly because of the **price** of `large`. |

In an earlier, longer test the latency alert also fired with severity `critical`, after 25 minutes. Alertmanager
then sent only the critical alert, and `am alert query --inhibited` listed the warning as `suppressed`. That is the
inhibit rule from Part 1 at work. If it happens to you, run that command and look.

So a **relative** alert (compared with the last hour) is fast, but it ends when the spike becomes the new
normal. An **absolute** alert (compared with a fixed budget) is slower, but it stays on. You need both.
And watch dollars, not only tokens: the same tokens can cost 15 times more on another model.

**Task 3: silence an alert.**

You know why latency is bad: the batch jobs. While you fix them, you do not want the latency alert again.
A **silence** mutes alerts that match some labels, for a set time. Prometheus still sees the problem;
Alertmanager just does not send it.

8. Add a silence for 1 hour:

   ```bash
   am silence add alertname=AskDocsLatencySLOBurn --duration=1h --author=you --comment="Slow because of the batch jobs. Fixing the cause."
   ```

   It prints the silence ID, for example `38c1dc1f-788b-4d25-aa97-1cbcb86f52b4`.

9. Check it:

   ```bash
   am silence query
   am alert query
   am alert query --silenced
   ```

   The first command lists your silence. In the second list, `AskDocsLatencySLOBurn` is gone. The third list shows
   it, with the state `suppressed`. In Alertmanager > **Silences** you see the same silence, and you can expire it there.

   If the latency alert is not firing yet, the second and third lists do not show it: that is fine. The silence
   still applies when the alert fires. Check Prometheus > **Alerts** (filter `AskDocsLatency`) to see its state.

   You can also make a silence in the UI: **New Silence** (top right), add the matcher, the duration and a
   comment, then **Create**.

10. End the spike:

    ```bash
    make spike-off
    ```

    The alerts end one by one. For each, Terminal 4 prints a `RESOLVED` line (`send_resolved: true`).
    The summary on that line is the last one from while the alert fired.
    - `CostSpike` has probably ended already (see the table above).
    - The latency alert ends within about 10 minutes. It is silenced, so you get no message for it.
    - `DailyBudgetForecast` stays on for up to 1 hour: the 1-hour pace still holds the spike until it slides out
      of the window. Spend is back to normal long before that: check `job:litellm_spend_usd_per_hour:rate5m`.
      If it is still firing 1 hour after its first message, Terminal 4 gets it again (`repeat_interval: 1h`).

11. Remove the silence before you leave (a forgotten silence hides the next real problem):

    ```bash
    am silence expire $(am silence query -q)
    ```

## Stretch task

`DailyBudgetForecast` uses the average pace of the last hour. It fired about 10 minutes into the spike.
A forecast that follows the **trend** reacts sooner. `predict_linear(v[30m], 3600)` fits a straight line through
the last 30 minutes of `v` and returns its value 1 hour from now.

1. Run in Prometheus, during a spike:

   ```
   predict_linear(job:litellm_spend_usd_per_hour:rate5m[30m], 3600) * 24
   ```

   It is the cost of 24 hours at the pace the trend reaches in 1 hour.
2. Add an alert `DailyBudgetTrend` to `k8s/alerting/cost-rules.yaml` that fires when this is above
   `llm:daily_budget_usd` for 5 minutes. Apply it, then run `make spike-on` again.
3. Which fires first, `DailyBudgetTrend` or `DailyBudgetForecast`? Does `DailyBudgetTrend` ever fire on a
   normal hour? (Hint: the trend jumps up and down when the status bot's prompt grows and resets.)

## Check your understanding

- An alert is `PENDING`. What must happen before Prometheus sends it to Alertmanager?
- Three alerts named `CostSpike` fire at the same time. How many messages does the receiver get, and why?
- What is the difference between a silence and an inhibit rule?
- The error SLO is 99%. In the last hour, 3% of questions failed. What is the burn rate? Which alert fires?
- Why did `CostSpike` resolve while the batch jobs were still running? Which alert covered that gap?
- Why is "the reply says the docs do not have the answer" a fair quality signal for this app? When would it not be?

## If something goes wrong

| Problem | Fix |
|---|---|
| `make lab-8` stops at `Waiting for 1 pods to be ready` | Check `kubectl get pods -A`. If a pod is `Pending` or `OOMKilled`, Docker needs more memory. Check `docker stats --no-stream aiobs-control-plane`. |
| `am ...` says `pods "alertmanager-monitoring-kube-prometheus-alertmanager-0" not found` | Alertmanager is not installed. Run `make lab-2`, then `make lab-8` again. |
| `am ...` says `command not found` | `am` is not defined in this terminal. Run the `am() { ... }` line from the Start step again. |
| `CostSpike` is not in Prometheus > **Alerts** | Check the indent in `cost-rules.yaml` (the alert starts with 8 spaces and `- alert:`), then apply it again. Check **Status** > **Rule health** for an error. |
| `CostSpike` stays green after 10 minutes | Is the spike on? `kubectl -n askdocs logs deploy/loadgen \| grep batch-job` must show answers. Check `job:litellm_spend_usd_per_hour:rate5m`: it must rise. If the last hour had a spike too, the 1-hour pace is already high: run `make spike-off`, wait 1 hour, then try again. |
| The alert is red in Prometheus, but Terminal 4 shows nothing | Is the label `team: askdocs` on the alert? Test the route: `am config routes test team=askdocs alertname=CostSpike`. Also, `logs -f` stops when the receiver pod restarts: run the Terminal 4 command again. |
| `DailyBudgetForecast` or `TokenBurnRateHigh` is yellow or red without a spike | Your budgets are below your normal use. Check `job:litellm_spend_usd:forecast24h` and `job:litellm_token_budget:burn_rate1h`, then raise the budgets as Part 3 says (we used $20 and 8,000,000). |
| A latency SLO alert fires without a spike | Your laptop is slower than ours. Check `job:askdocs_slow_requests:ratio_rate1h`. Use a bigger bucket, for example `le="60.0"`, in `k8s/alerting/slo-rules.yaml`. |
| The model server restarts during the spike | Check `kubectl -n askdocs get pod -l app=ollama` (RESTARTS) and `docker stats`. Start the spike with 1 batch job instead of 2: `kubectl -n askdocs set env deploy/loadgen SPIKE_JOBS=1`. |

## Clean up / reset

- Stop the spike and remove your silences:

  ```bash
  make spike-off
  am silence expire $(am silence query -q)
  ```

- To go back to the start of this lab, put the starter rules back:

  ```bash
  git checkout k8s/alerting/cost-rules.yaml
  make lab-8
  ```

- Alertmanager stays on in every lab from Lab 2 on (it uses about 50 MB). The rules and the receiver stay until
  you delete them: `kubectl delete -f k8s/alerting/`.

## Reference values

Measured on 2026-12-09 (local time, IST = UTC + 5:30), with the standard load (`make load-on`: 5 users and the
status bot) running the whole time, Langfuse off, Loki and Alloy on. `make lab-8` finished at 04:04,
`make spike-on` ran at 04:15:10 and `make spike-off` at 04:35:02. **Your numbers will differ**: they depend on your CPU.

PromQL: Prometheus **Query** page. Times of notifications: Terminal 4 (UTC).

| Value | Result | Query or place | Window or time |
|---|---|---|---|
| Questions per minute | 3.2 | `sum(rate(askdocs_requests_total[10m]))*60` | 04:04–04:14 |
| p95 answer time | 14.1 s | `histogram_quantile(0.95, sum by (le) (rate(askdocs_request_duration_seconds_bucket[10m])))` | 04:04–04:14 |
| Latency SLO: share of answers over 45 s | 1.8% (burn rate 0.18) | `job:askdocs_slow_requests:ratio_rate1h` | 1 h to 04:14 |
| Error SLO: share of failed questions | 0% | `job:askdocs_failed_requests:ratio_rate1h` | 1 h to 04:14 |
| Quality SLO: share of "no answer" replies | 7.2% (burn rate 0.72) | `job:askdocs_no_answer:ratio_rate1h` | 1 h to 04:14 |
| Spend per hour, normal load | $0.34 (5 min pace), $0.42 (1 h pace) | `job:litellm_spend_usd_per_hour:rate5m`, `...:rate1h` | 04:14 |
| Spend per hour, by user | status bot $0.27, each person $0.01–0.02 | `sum by (end_user) (rate(litellm_spend_metric_total[5m]))*3600` | 04:56 (after the spike) |
| Budget forecast, normal load | $10.12 for 24 h (budget $15); a daily budget lasts 36 h | `job:litellm_spend_usd:forecast24h`, `job:litellm_daily_budget:hours_it_lasts` | 04:14 |
| Tokens per day at the 1-hour pace | 4.2 million (burn rate 0.70 against 6 million) | `sum(rate(litellm_total_tokens_metric_total[1h]))*86400` | 1 h to 04:14 |
| `CostSpike` | `PENDING` at 04:17, notification at 04:19:09 (22:49:09 UTC), `$2.28 per hour` | Prometheus **Alerts**, Terminal 4 | 2 and 4 min after `spike-on` |
| Spend per hour in the spike | peak $5.24 (04:21), then $2.6–3.6 | `job:litellm_spend_usd_per_hour:rate5m` | 04:17–04:35 |
| `DailyBudgetForecast` | notification at 04:24:39, `the next 24 hours cost $22.89` | Terminal 4 | 9.5 min after `spike-on` |
| `AskDocsLatencySLOBurn` (warning) | notification at 04:34:49, `23.98% of answers took over 45 s` | Terminal 4 | 19.5 min after `spike-on` |
| `CostSpike` resolved | 04:35:10, while the spike still ran (5 min pace $2.6, 1 h pace $1.34) | Terminal 4, the 2 recording rules | 20 min after `spike-on` |
| `TokenBurnRateHigh` | did not fire; the 1-hour burn rate stayed at 0.89–0.92 against our first budget of 5 million (0.74–0.77 against 6 million) | `job:litellm_token_budget:burn_rate1h` | 04:15–04:35 |
| `DailyBudgetForecast` after the spike | sent again at 05:24:40, 1 hour after the first message (`repeat_interval: 1h`); resolved at 05:32:40 | Terminal 4 | 50 and 58 min after `spike-off` |
| Silence | `amtool silence add` printed the ID; `alert query --silenced` showed `AskDocsLatencySLOBurn` as `suppressed` | `am ...` (Task 3) | 04:34:52 |
| Inhibit (earlier test, `premium` spike, 25 min) | `AskDocsLatencySLOBurn` critical sent at 02:56:19; the warning listed as `suppressed` by `alert query --inhibited` | Terminal 4, `am alert query --inhibited` | 2026-12-09 02:31–02:56 |

Notes:
- Memory: the kind node used 9.3 GiB at the end of Lab 7 (with Langfuse). In Lab 8 it used 8.0–8.7 GiB under
  normal load and up to 8.9 GiB in the spike (`docker stats --no-stream aiobs-control-plane`, sampled every minute).
  By namespace (PromQL `sum by (namespace) (container_memory_working_set_bytes{container!=""})`): `askdocs` 4.9 GB
  (`ollama` 3.8 GB, `litellm` 1.0 GB), `monitoring` 1.15 GB (Alertmanager 49 MB, alert receiver 15 MB),
  `kube-system` 1.1 GB, `tracing` 0.2 GB, `logging` 0.15 GB.
- While `make lab-8` runs, Langfuse starts for a few minutes (the Lab 7 steps) and then stops.
- The token burn rate rows use the final budget of 6 million tokens. We measured 0.85 with a first budget of
  5 million, which was too close to 1 for normal load.
