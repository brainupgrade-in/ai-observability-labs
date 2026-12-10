# Lab 4: Grafana dashboards as code

**Goal:** use two ready dashboards for the AI app, add panels to one of them in the Grafana UI, and save the
result as a JSON file in Git, so Grafana loads it from code.
**Time:** about 40 minutes, plus 10 minutes of load before you start.

## What you will build

```
k8s/monitoring/dashboards/*.json  --kubectl apply -k-->  ConfigMaps (label grafana_dashboard=1)
                                                               |
                                          Grafana sidecar  <---+  watches for that label
                                                |
                                                v
                                  Grafana > Dashboards > AI Observability
                                    - AskDocs RED              (/d/askdocs-red)
                                    - AskDocs token economics  (/d/askdocs-tokens)
```

- A **ConfigMap** is a small Kubernetes object that holds a file. Here, each one holds one dashboard JSON file.
- The **sidecar** is a helper container in the Grafana pod. It finds ConfigMaps with the label
  `grafana_dashboard: "1"` and loads them into Grafana. The kube-prometheus-stack Helm chart turns it on.
- **Dashboards as code** means the JSON file in Git is the source of truth. A change in the UI is lost
  unless you save it back to the file.

Reminder: the gateway has a second model name, `premium` (Lecture 3.3). It runs the **same** local model, but the
made-up price is 3 times higher ($3 per 1M input tokens, $15 per 1M output tokens). The `status-bot` uses it.
This gives the token dashboard 2 models to compare. See `k8s/base/20-litellm.yaml`.

## Start

```bash
make lab-4
```

This brings the cluster to the end of Lab 3 (Lab 2 and Lab 3 solutions, load on). Then it loads the two
dashboards from `k8s/monitoring/dashboards/`. It takes 2–5 minutes.

**Wait 10 minutes** so the dashboards have data. Then open http://localhost:3000 and log in with
`admin` / `lab-admin`.

## Part 1: The dashboards come from Git

1. List the two dashboard ConfigMaps:

   ```bash
   kubectl -n monitoring get configmap dashboard-askdocs-red dashboard-askdocs-tokens -L grafana_dashboard
   ```

   You should see:

   ```
   NAME                       DATA   AGE   GRAFANA_DASHBOARD
   dashboard-askdocs-red      1      2m    1
   dashboard-askdocs-tokens   1      2m    1
   ```

2. Open `k8s/monitoring/dashboards/kustomization.yaml`. It turns each JSON file into a ConfigMap, adds the label
   `grafana_dashboard: "1"`, and adds the annotation `grafana_folder: AI Observability`.

3. Open `k8s/monitoring/values.yaml` and find `sidecar`. The setting `folderAnnotation: grafana_folder` tells the
   sidecar to put each dashboard in the folder named by that annotation.

4. In Grafana, go to **Dashboards** > **AI Observability**. You should see **AskDocs RED** and
   **AskDocs token economics**.

5. Each dashboard has a fixed **uid** (a short ID in the JSON). The uid gives the dashboard a fixed address,
   even after you reinstall Grafana:

   | Dashboard | uid | Address |
   |---|---|---|
   | AskDocs RED | `askdocs-red` | http://localhost:3000/d/askdocs-red |
   | AskDocs token economics | `askdocs-tokens` | http://localhost:3000/d/askdocs-tokens |

## Part 2: The RED dashboard

Open http://localhost:3000/d/askdocs-red. It has 3 sections (Grafana rows). The first holds the 4 stat panels and the 3 RED time series:

| Row | Panels | Method |
|---|---|---|
| RED: rate, errors, duration | questions per minute, error share, p95 answer time, model calls per question | **RED** for services: **R**ate, **E**rrors, **D**uration |
| Inside one answer | tool calls per minute, p95 time of one model call, requests in progress at the gateway | where the time goes |
| USE: utilization and saturation | CPU per app, memory per app, CPU load per core | **USE** for machines: **U**tilization, **S**aturation, **E**rrors |

The p95 panels read the Lab 3 recording rule `job:askdocs_request_duration_seconds:p95_5m`.
A recording rule is fast, so the dashboard loads quickly.

To see the query behind a panel, hover over the panel title, open the menu (**⋮**) and choose **Edit**.
Read the query, then click **Back** and **Exit edit** (top right). Do not save.

Answer with the dashboard:
- How many questions per minute does AskDocs answer?
- Which app uses the most CPU? (Answer: `ollama`. The model runs on the CPU.)
- Is the p95 of one model call close to the p95 of a whole answer? What does that tell you?

## Part 3: Variables, links and annotations

The token dashboard has a **variable**, and the RED dashboard has a **link** and an **annotation**.

| Feature | What it is | Where |
|---|---|---|
| Variable `end_user` | A drop-down list at the top. Every query uses `{end_user=~"$end_user"}`, so you can pick one user or all. | token dashboard, top left (**User**) |
| Link | A button that opens another dashboard and keeps the time range | RED dashboard, top: **AskDocs token economics** |
| Annotation | A vertical line on every graph at the time of an event | RED dashboard, toggle **Deploys** |

1. Open http://localhost:3000/d/askdocs-tokens. In **User**, pick only `status-bot`. All panels now show the bot only.
   Set it back to **All**.

2. The variable's values come from Prometheus with this query:

   ```
   label_values(litellm_spend_metric_total, end_user)
   ```

3. Make a "deploy": restart AskDocs.

   ```bash
   kubectl -n askdocs rollout restart deploy/askdocs
   ```

4. Wait 1–2 minutes. Open the RED dashboard and set the time range to **Last 15 minutes**.
   You should see an orange dashed line on the graphs. Hover over the small triangle at the bottom of the line.
   It says `Deploy: askdocs`.

The annotation is a Prometheus query, so it needs no extra tool. It finds Deployments whose `generation`
(a number that goes up when the Deployment changes) changed in the last minute:

```
changes(kube_deployment_metadata_generation{namespace="askdocs", deployment!="loadgen"}[1m]) > 0
```

The restart also cleared the chat history that AskDocs keeps in memory. Look at the token dashboard after
10 minutes. Can you see the effect on `status-bot`?

## Part 4: Build panels in the UI

The token dashboard has spend, spend per user and tokens per user. You will add 2 panels and 1 link.

**Task 1: mean prompt size.** The mean prompt size is the input tokens the model read for each model call.

1. Open http://localhost:3000/d/askdocs-tokens and click **Edit** (top right).
2. Click **Add panel** (below the panels), then **Configure visualization**.
3. In the query editor, switch from **Builder** to **Code**. Paste this query:

   ```
   sum by (end_user) (increase(litellm_input_tokens_metric_total{end_user=~"$end_user"}[10m]))
   /
   sum by (end_user) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", end_user=~"$end_user"}[10m]))
   ```

4. Click **Run queries**. You should see one line per user.
5. On the right, under **Suggestions**, click **Line chart**. Then set **Title** to `Mean prompt size, by user`.
6. Click **Back** (top right) to return to the dashboard. Stay in edit mode.

**Task 2: spend by model.** Add a second panel in the same way, with this query and the title
`Spend per hour, by model`:

```
sum by (requested_model) (rate(litellm_spend_metric_total{end_user=~"$end_user"}[10m])) * 3600
```

You should see 2 lines: `small` and `premium`. The label `requested_model` is the model name AskDocs asked the
gateway for. (The label `model` is the real model behind it. It is `llama3.2:3b` for both.)

**Task 3: a link to the RED dashboard.**

1. Still in edit mode, click the gear icon (**Dashboard settings**) on the right edge.
2. Find **Links** at the bottom and click **+**.
3. Set **Title** to `AskDocs RED`, **Type** to `Link`, **URL** to `/d/askdocs-red`.
4. Turn on **Include current time range**.

You should see an **AskDocs RED** button at the top of the dashboard.

## Part 5: Save the dashboard as code

Grafana cannot save this dashboard, because it was loaded from a file ("provisioned").
That is good: the file in Git stays the only source. You export the JSON and put it in the file.

1. Click **Save** (top right). Grafana says the dashboard "cannot be saved from the Grafana UI".
2. Open **Advanced options** and set **Model** to **Classic**. (Grafana 13 shows a newer "V2 Resource" format
   by default. The Helm chart's sidecar needs the classic format.)
3. Click **Save JSON to file**. Your browser downloads `AskDocs token economics-<number>.json`.
4. Click **Cancel**, then **Exit edit** > **Discard**.
5. Move the file over the old one. Run this from the labs repo folder (change the path if your browser saves
   files somewhere else):

   ```bash
   mv ~/Downloads/AskDocs\ token\ economics-*.json k8s/monitoring/dashboards/askdocs-tokens.json
   ```

6. Check that the uid did not change, then load the file:

   ```bash
   grep '"uid": "askdocs-tokens"' k8s/monitoring/dashboards/askdocs-tokens.json
   make dashboards
   ```

   You should see `configmap/dashboard-askdocs-tokens configured`.

7. Wait about 1 minute, then reload the dashboard in the browser. Your 2 panels and the link are still there.
   They now come from Git.

8. See your change as a code change (this is what a reviewer would see in a pull request):

   ```bash
   git diff --stat k8s/monitoring/dashboards/
   ```

Stuck? Run `make lab-4-solution`. It loads the finished dashboard from `labs/solutions/lab-04/`.
It does not change your file in `k8s/monitoring/dashboards/`.

## Stretch task

Add the **Deploys** annotation to the token dashboard too, so you can see a prompt-size drop next to a restart.
Copy the annotation from the RED dashboard: in the RED dashboard JSON (`k8s/monitoring/dashboards/askdocs-red.json`),
find `"name": "Deploys"` and copy that object into the `annotations.list` of `askdocs-tokens.json`.
Run `make dashboards` and check the result.

## Check your understanding

- Someone changed a panel in the Grafana UI last week. Today Grafana restarted and the change is gone. Why?
- Why do the dashboards use fixed uids such as `askdocs-red`?
- The status bot is 1 of 6 users. Why can it be the biggest line on the **Spend per hour, by model** panel?
- The mean prompt size of `status-bot` keeps going up, and then drops to about 280 after a restart. What does
  AskDocs keep in memory that explains this? (Section 9 fixes it.)

## If something goes wrong

| Problem | Fix |
|---|---|
| The **AI Observability** folder is missing | Wait 1 minute. Check the ConfigMaps (Part 1, step 1). Check the sidecar log: `kubectl -n monitoring logs deploy/monitoring-grafana -c grafana-sc-dashboard --tail=20` |
| A panel says **No data** | Is the load on (`make status` shows `loadgen` Running)? Wait 10 minutes. Recording rules need the Lab 3 solution: run `make lab-3-solution`. |
| The **Deploys** line does not appear | Wait 2 minutes after the restart and use a short time range, such as **Last 15 minutes**. Check that the **Deploys** toggle is on. |
| After `make dashboards`, the dashboard is empty or missing | You saved the **V2 Resource** format. Export again with **Model: Classic**. The file must start with `{` and contain `"panels"`. |
| A second dashboard with the same name appears | The `uid` in your file changed. Set it back to `"uid": "askdocs-tokens"` and run `make dashboards`. |
| Grafana shows "Unsaved changes" when you leave | Click **Discard**. Your work is in the JSON file, not in Grafana. |
| `mv` says `target ... is not a directory` | You downloaded the file more than once. Delete the older files in `~/Downloads` and run `mv` again. |

## Clean up / reset

- To go back to the start of this lab, put the starter file back and reload it:

  ```bash
  git checkout k8s/monitoring/dashboards/askdocs-tokens.json
  make dashboards
  ```

- `make lab-4` also resets the whole lab (it reloads the dashboards from `k8s/monitoring/dashboards/`).
- Keep the cluster running for Lab 5. To stop the simulated users for now: `make load-off`.

## Reference values

Measured on 2026-12-08 at 20:38 (local time), with the standard load (`make load-on`: 5 users and the status bot) running for more than
10 minutes. **Your numbers will differ**: they depend on your CPU.

| Panel | Value | Query | Window |
|---|---|---|---|
| Questions per minute | 3.16 | `sum(rate(askdocs_requests_total[5m])) * 60` | 5 min |
| Error share | 0% | `(sum(rate(askdocs_requests_total{status="error"}[5m])) or vector(0)) / sum(rate(askdocs_requests_total[5m]))` | 5 min |
| p95 answer time | 23.5 s | `max(job:askdocs_request_duration_seconds:p95_5m)` | 5 min |
| p50 answer time | 9.6 s | `histogram_quantile(0.5, sum by (le) (rate(askdocs_request_duration_seconds_bucket[5m])))` | 5 min |
| Model calls per question | 2.0 | `sum(rate(askdocs_model_calls_total[10m])) / sum(rate(askdocs_requests_total[10m]))` | 10 min |
| p95 time of one model call | 14.5 s | `histogram_quantile(0.95, sum by (le) (rate(litellm_llm_api_latency_metric_bucket[5m])))` | 5 min |
| CPU of `ollama` (cores) | 2.69 (all other apps below 0.01) | `sum by (container) (rate(container_cpu_usage_seconds_total{namespace="askdocs", container!=""}[5m]))` | 5 min |
| Spend per hour (now) | $0.32 | `sum(rate(litellm_spend_metric_total[10m])) * 3600` | 10 min |
| Spend per hour, `premium` / `small` | $0.19 / $0.13 | `sum by (requested_model) (rate(litellm_spend_metric_total[10m])) * 3600` | 10 min |
| Spend in the last hour, `status-bot` | $0.133 (humans: $0.015–$0.024 each) | `sort_desc(end_user:litellm_spend_usd:increase1h)` | 1 hour |
| Input tokens per minute (all users) | 2,238 | `sum(end_user:litellm_input_tokens:rate5m) * 60` | 5 min |
| Input per output token | 11.1 | `sum(rate(litellm_input_tokens_metric_total[10m])) / sum(rate(litellm_output_tokens_metric_total[10m]))` | 10 min |
| Mean prompt size, `status-bot` | 556 tokens per model call (12 minutes after a restart) | `sum by (end_user) (increase(litellm_input_tokens_metric_total[10m])) / sum by (end_user) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions"}[10m]))` | 10 min |
| Mean prompt size, humans | 266–302 tokens per model call | same query | 10 min |

Notes:
- The status bot is 1 of 6 users, but it spends more than all 5 humans together. Two reasons: its prompt grows
  with its chat history, and it uses the `premium` model price.
- Its mean prompt size starts at about 280 tokens after an AskDocs restart and grows to about 850, where the
  history limit (`MAX_HISTORY = 30` messages in `apps/askdocs/app/main.py`) stops it.
- Memory: this lab adds no new pods. The kind node used 6.5 GB before the lab and 6.8 GB after 12 minutes of load
  (`docker stats --no-stream aiobs-control-plane`). The extra 0.3 GB is the model server under load, not the dashboards.
