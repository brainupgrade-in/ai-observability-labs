# Root-cause note: AskDocs release 1.1.0 re-sent each user's chat history and raised the AI bill by about 75%

Our filled-in note for the capstone (`labs/lab-10.md`), with the numbers of our run. Yours will differ.

**Date:** 2026-12-09 | **Written by:** the AskDocs on-call engineer | **Status:** fixed (rolled back)

## 1. Symptom

Finance reported that the AI bill for AskDocs "doubled overnight", with no new users. No alert fired.

## 2. Impact

| Value | Normal | During the incident | Query |
|---|---|---|---|
| Spend per hour (US dollars) | $0.145 | $0.22–0.29 (about 1.5–2.0 times) | `sum(rate(litellm_spend_metric_total[10m])) * 3600` at 08:52, and `[5m]` every 5 minutes from 09:07 to 09:22 |
| Input tokens per minute | 1,529 | 3,645 (2.4 times) | `sum(rate(litellm_input_tokens_metric_total[10m])) * 60` at 08:52 and 09:13 |
| Extra spend in total, until the fix | - | $0.04 in 31 minutes (night $0.108; the same 31 minutes at the normal pace $0.067) | `sum(increase(litellm_spend_metric_total[31m]))` at 09:23:21, compared with `sum(increase(litellm_spend_metric_total[15m]))` at 08:52 × 31/15 |
| Users affected | - | all 5 users (`user-asha` ... `user-eli`). Not the status bot. | per-key query in section 4 |

Other effects: answers got much slower. p95 answer time went from 22 s to 102 s
(`max(job:askdocs_request_duration_seconds:p95_5m)` at 08:52 and 09:13). Because each user waits for the answer,
users asked fewer questions: 3.28 per minute before, 2.56 at 09:13 (`sum(rate(askdocs_requests_total[10m])) * 60`).
That is why the bill rose by less than the tokens per question did. No errors.

## 3. Timeline

Local time (IST).

| Time | What happened | Where you saw it |
|---|---|---|
| 08:36–08:52 | Spend normal: $0.145 per hour, 268 input tokens per model call | `make spend` at 08:52 |
| 08:52:13 | AskDocs release 1.1.0 deployed | orange deploy marker on the RED dashboard; `kubectl -n askdocs rollout history deploy/askdocs` |
| 08:52–09:05 | Input tokens per model call rise step by step: 259, 505, 754, 892 (5-minute means) | TraceQL metrics query in section 4 |
| 09:07 | Spend per hour at its highest: $0.287 | `sum(rate(litellm_spend_metric_total[5m])) * 3600` |
| 09:13 | "Morning": investigation starts. Spend per hour $0.253 | `make spend` |
| 09:23:21 | Fix: rollback to release 1.0.0 (`make lab-10-solution`) | second deploy marker |
| 09:35 | Prompt size back to normal: 294 input tokens per model call | `make spend` (see section 6) |

## 4. Evidence

| Signal | Query or place | Window | What it shows |
|---|---|---|---|
| Metrics (dashboard) | RED dashboard and token dashboard, **Last 1 hour** | 08:13–09:13 | Spend and **Mean prompt size, by user** step up after the deploy marker, for all 5 users. The status bot's line stays flat. **Model calls per question** stays at about 1.7. |
| Metrics (PromQL) | `sum by (api_key_alias) (increase(litellm_input_tokens_metric_total[10m])) / sum by (api_key_alias) (increase(litellm_proxy_total_requests_metric_total{route="/chat/completions", status_code="200"}[10m]))` | 10 min, at 08:52 and 09:13 | Users: 240–279 before, 947–1,098 after (about 3.8 times). `agent-status-bot`: 281 before and after. |
| Metrics (PromQL) | `sum(rate(askdocs_model_calls_total[10m])) / sum(rate(askdocs_requests_total[10m]))` | 10 min, at 08:52 and 09:13 | 1.72 before, 1.68 after: the agent does not loop more. Bigger calls, not more calls. |
| Logs (LogQL) | `{app="askdocs"} \| json \| event="request" \| user="asha" \| line_format "{{.session}} in={{.tokens_in}} calls={{.model_calls}}"` | Last 1 hour | Before: a new `session` per question (`asha-1796...`), `in` 422–578. After: `session` is `asha` every time, and `in` grows 498, 976, 1,370, 1,642, 2,022, then stays at 1,800–2,017. |
| Logs (LogQL) | `count(sum by (session) (count_over_time({app="askdocs"} \| json \| event="request" \| user!="status-bot" [10m])))` | 10 min, at 08:52 and 09:13 | 24 sessions before (one per question), 5 after (one per user). |
| Traces (TraceQL) | `{ name = "chat small" } \| avg_over_time(span.gen_ai.usage.input_tokens) by (resource.service.version)` | 08:40–09:13, 5-minute steps | `1.0.0`: 258–277. `1.1.0`: 259, 505, 754, 892. |
| Traces (one trace) | `{ resource.service.version = "1.1.0" && span.gen_ai.conversation.id = "asha" }`, trace `9918a7df...` at 09:07:57 | one question | The first `chat small` (before any tool runs) has 1,033 input tokens. A `1.0.0` trace of the same user at 08:51 has 275. The first call holds only the system prompt, the tools, the history and the question, so about 750 of the 1,033 tokens are history (the status bot's call, with no history, has 281). `gen_ai.conversation.id` = `asha`. |

Suspects we ruled out:

- **More users or more questions**: questions per minute went down (3.28 to 2.56).
- **The status bot** (the noisy agent of Lab 9): its spend ($0.016 to $0.014 per hour) and its prompt (281 tokens) did not change.
- **A longer system prompt or tool list**: the status bot gets the same system prompt and tools, and its prompt did not grow.
- **A retry loop on failed tools** (the other change in 1.1.0: `TOOL_ERROR_RATE` 0.1 to 0.02): model calls per question did not go up, and the failed tool calls stayed few (1–3 per 10 minutes before, 2 after:
  `sum by (error) (count_over_time({app="askdocs"} | json | event="tool_call" | status="error" [10m]))`).

## 5. Root cause

Release 1.1.0 turned on follow-up questions (`FOLLOW_UP_TURNS=4`). AskDocs now keeps one chat session per user and
sends the user's last 4 questions, with their tool results and answers, again with **every** model call. Each
question has about 2 model calls, so each earlier question is paid for many times. Input tokens per model call of
the users rose from about 260 to about 1,000. Input tokens are 90–97% of all tokens, so the bill followed.

## 6. Fix

At 09:23:21 we rolled back to release 1.0.0 (`make lab-10-solution`: `FOLLOW_UP_TURNS=0`). 12 minutes later
(`make spend`, 09:35): 294 input tokens per model call and 1.63 model calls per question, close to the evening
(268 and 1.72). The spend per hour was $0.078, below normal, because other work on the laptop slowed every
answer at that time. In a repeat of the drill, 16 minutes after its rollback (10:10): $0.136 per hour,
267 input tokens per model call, 1.72 model calls per question. The same as before the release.

## 7. Prevention

- **An alert on prompt size, not only on dollars.** The Lab 8 cost alerts look for a fast spike, a daily
  forecast above $15 or a fast token burn, and a slow step to 2 times a small bill hits none of the three. The new rule is in
  `labs/solutions/lab-10/prompt-size-alert.yaml`. Alert when the mean prompt size of a gateway key is above 600
  input tokens per model call (normal: about 270) for 10 minutes. Its condition was true from 09:02 for all 5
  users. In a repeat of the drill, the alert fired 18 minutes after the release.
- **Follow-ups only when the user asks for them**: keep history only inside an explicit chat session
  (`session_id`), not for every one-off question.
- **Cap the history in tokens, not in questions**: for example, keep at most 300 tokens of history, or send a
  short summary instead of the full tool results.
- **Check the cost of a release before it goes out**: run the load generator against the new release for 15
  minutes and compare `make spend` with the old release.
