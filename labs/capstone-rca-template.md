# Root-cause note: <one line: what happened>

Copy this file, for example to `my-rca.md`, and fill in each part. Keep it short: 1 page.
Every claim needs evidence: a query, its time window and its result.

**Date:** <date> | **Written by:** <your name> | **Status:** <open / fixed>

## 1. Symptom

What did people see, and who reported it? One or two sentences.

## 2. Impact

| Value | Normal | During the incident | Query |
|---|---|---|---|
| Spend per hour (US dollars) | | | |
| Input tokens per minute | | | |
| Extra spend in total, until the fix | | | |
| Users affected | | | |

Other effects (for example slower answers, errors), if any.

## 3. Timeline

Times in your local time zone. Use the deploy marker, the graphs and the log lines.

| Time | What happened | Where you saw it |
|---|---|---|
| | Spend was normal | |
| | | |
| | Fix applied | |
| | Spend back to normal | |

## 4. Evidence

One row per signal. Write the exact query, so another person can run it again.

| Signal | Query or place | Window | What it shows |
|---|---|---|---|
| Metrics (dashboard) | | | |
| Metrics (PromQL) | | | |
| Logs (LogQL) | | | |
| Traces (TraceQL, one trace) | | | |

Suspects you ruled out, and the evidence for each:

- <suspect>: <why not>

## 5. Root cause

What changed, and why it made each question cost more. 2–4 sentences.

## 6. Fix

What you did to stop it, when, and the numbers after the fix.

## 7. Prevention

- An alert that would have found it earlier (the PromQL and the threshold):
- A change to the release process or the code:
